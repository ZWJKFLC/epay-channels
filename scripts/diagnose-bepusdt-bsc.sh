#!/bin/bash
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
umask 077

program=/usr/local/sbin/bepusdt-diag
selection=/etc/bepusdt-diag-container
die() { echo "$*" >&2; exit 1; }
usage() {
    printf '%s\n' 'Commands: status | order ORDER_ID [0xTXID] | scan UNIX_SECONDS BLOCK' >&2
    exit 2
}

# Installation is available only as a local argument. The sudo rule permits zero arguments.
if [[ ${1-} == --install && $# -le 2 ]]; then
    [[ $EUID == 0 ]] || { echo 'Run installation as root.' >&2; exit 1; }
    id ray >/dev/null
    for dependency in docker python3 visudo timeout flock; do
        command -v "$dependency" >/dev/null || die "Missing dependency: $dependency"
    done
    container=${2-}
    if [[ -z $container ]]; then
        container=$(docker ps --format '{{.Names}} {{.Ports}}' | awk '/:4040->8080\/tcp/{print $1}')
    fi
    [[ $container =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || die 'Specify one container: --install CONTAINER_NAME'
    docker inspect --type container "$container" >/dev/null
    rule=$(mktemp)
    trap 'rm -f -- "$rule"' EXIT
    printf '%s\n' 'ray ALL=(root) NOPASSWD: /usr/local/sbin/bepusdt-diag ""' > "$rule"
    visudo -cf "$rule"
    install -d -m 0755 /usr/local/sbin
    if ! [[ $0 -ef $program ]]; then
        install -o root -g root -m 0755 -- "$0" "$program"
    fi
    printf '%s\n' "$container" > "$selection"
    chmod 0600 "$selection"
    install -o root -g root -m 0440 "$rule" /etc/sudoers.d/bepusdt-diag
    printf '%s\n' 'Installed. Route diag bepusdt commands in the existing SSH dispatcher (see scripts/bepusdt-diag.md).'
    exit 0
fi

# Prefix the existing forced command with this wrapper. Only the fixed administrator-supplied argv is forwarded.
if [[ ${1-} == --ssh ]]; then
    shift
    case ${SSH_ORIGINAL_COMMAND-} in
        'diag bepusdt '*)
            request=${SSH_ORIGINAL_COMMAND#diag bepusdt }
            [[ $request != *$'\n'* && ${#request} -le 240 ]] || usage
            exec sudo -n -- "$program" <<< "$request" ;;
        *) [[ ${1-} == /* ]] || usage; exec "$@" ;;
    esac
fi

if [[ $# == 0 ]]; then
    IFS= read -r -t 5 -n 256 request || usage
    [[ ${#request} -lt 256 && $request =~ ^[a-zA-Z0-9._:\ -]+$ ]] || usage
    read -r -a args <<< "$request"
    set -- "${args[@]}"
fi
case "${1-}" in
    status) [[ $# == 1 ]] || usage ;;
    order)
        [[ $# -ge 2 && $# -le 3 && $2 =~ ^[A-Za-z0-9._:-]{1,128}$ ]] || usage
        [[ $# == 2 || $3 =~ ^0x[0-9A-Fa-f]{64}$ ]] || usage ;;
    scan)
        [[ $# == 3 && $2 =~ ^[1-9][0-9]{9}$ && $3 =~ ^[1-9][0-9]{0,11}$ ]] || usage ;;
    *) usage ;;
esac

IFS= read -r container < "$selection" || die 'Run --install first.'
docker inspect --type container --format 'container={{.Name}} state={{.State.Status}} started={{.State.StartedAt}} restarts={{.RestartCount}}' "$container"
if [[ $1 != scan ]]; then
    pid=$(docker inspect --format '{{.State.Pid}}' "$container")
    [[ $pid =~ ^[1-9][0-9]*$ ]] || die 'Container is not running.'
    data=/proc/$pid/root/var/lib/bepusdt
    [[ -f "$data/sqlite.db" ]] || die 'Default SQLite database unavailable.'
    timeout -k 2 12 python3 -I -B - "$data" "$@" <<'PY'
import os, sqlite3, sys
from urllib.parse import urlsplit

# Pin the container data directory as this reader's root before SQLite resolves its WAL paths.
os.chdir(sys.argv[1])
os.chroot('.')
db = None
try:
    db = sqlite3.connect('file:sqlite.db?mode=ro', uri=True, timeout=2)
    db.execute('PRAGMA query_only=ON')
    db.execute('PRAGMA trusted_schema=OFF')
    db.execute('BEGIN')
    row = db.execute("SELECT v FROM bep_conf WHERE k='rpc_endpoint_bsc'").fetchone()
    host = urlsplit(row[0]).hostname if row and row[0] else None
    providers = {'binance-smart-chain-public.nodies.app': 'nodies-default', 'public.1rpc.io': '1rpc', 'bsc-rpc.publicnode.com': 'publicnode'}
    print('bsc_rpc_endpoint=' + providers.get(host, 'custom' if host else 'unset'))
    if sys.argv[2] == 'order':
        cols = 'trade_type,amount,status,notify_num,notify_state,ref_block_num,expired_at'
        rows = db.execute('SELECT ' + cols + ' FROM bep_order WHERE order_id=? LIMIT 2', (sys.argv[3],)).fetchall()
        print('order(' + cols + ')=', rows or 'not found')
        if len(sys.argv) == 5:
            tx = sys.argv[4].lower()
            counts = db.execute('SELECT COUNT(*), COUNT(CASE WHEN order_id=? THEN 1 END) FROM bep_order WHERE ref_hash=? COLLATE NOCASE', (sys.argv[3], tx)).fetchone()
            print('tx_matches(total,this_order)=', counts)
except (sqlite3.Error, ValueError) as exc:
    sys.exit('SQLite query or RPC setting unreadable: ' + getattr(exc, 'sqlite_errorname', type(exc).__name__))
finally:
    if db is not None:
        db.close()
PY
    exit 0
fi

# Log timestamps follow the container timezone. Only emit counts, never raw log lines.
exec 9>/run/bepusdt-diag-scan.lock
flock -n 9 || { echo 'Scan already in progress.' >&2; exit 1; }
window=$(docker exec "$container" date -d "@$2" '+%Y-%m-%d %H')
block=$3
if ! summary=$(timeout -k 2 55 docker exec "$container" sh -ec '
    count=0
    for f in /var/log/bepusdt/task*.log /var/log/bepusdt/task*.log.gz; do
        [ -f "$f" ] || continue
        count=$((count+1))
        [ "$count" -le 8 ] || exit 1
        case "$f" in *.gz) timeout -s KILL 8 gzip -dc "$f" ;; *) timeout -s KILL 8 cat "$f" ;; esac
    done
    [ "$count" -gt 0 ]
' | LC_ALL=C awk -v hour="$window" -v block="$block" '
    index($0,hour) {
        lines++; s=tolower($0)
        if (s ~ /paid subscription|payment required/) paid++
        if (s ~ /bsc|binance.smart.chain/) {
            bsc++
            if (s ~ /error|warn|timeout|http[^0-9]*(429|403)/) {
                errors++
                stamp=substr(s,index(s,hour),19)
                if (stamp ~ /^[0-9: -]+$/ && stamp >= last_error) {
                    last_error=stamp; reason="unclassified"
                    if (s ~ /rate.limit|too many requests|429/) reason="rate_limit"
                    else if (s ~ /paid subscription|payment required/) reason="subscription"
                    else if (s ~ /specify an address/) reason="address_filter_required"
                    else if (s ~ /batch limit|batch size|too many block|range limit|too many results|response size/) reason="batch_or_range_limit"
                    else if (s ~ /timeout|timed out|deadline exceeded/) reason="timeout"
                    else if (s ~ /403|forbidden|unauthorized/) reason="access_denied"
                    method=(s ~ /eth_getlogs/ ? "getLogs" : (s ~ /eth_getblockbynumber/ ? "getBlockByNumber" : "unknown"))
                }
            }
            if (s ~ /eth_getlogs/) event_logs++
            if (s ~ /paid subscription|payment required/) bsc_paid++
            if (match(s, /\(bsc\): [0-9]+ [^0-9 ]+ [0-9]+/)) {
                split(substr(s,RSTART,RLENGTH),r," "); if (r[2]+0<=block && r[4]+0>=block) covered++
                if (r[4]+0 > highest) highest=r[4]+0
            }
        }
    }
    END {if (!lines) exit 3; printf "log_hour=%s lines=%d bsc_lines=%d bsc_warning_or_error=%d bsc_getlogs_mentions=%d subscription_mentions=%d bsc_subscription_mentions=%d bsc_ranges_covering_payment_block=%d\n",hour,lines,bsc,errors,event_logs,paid,bsc_paid,covered;
         printf "highest_logged_block=%d last_bsc_error_time=%s method=%s reason=%s\n",highest,last_error,method,reason}'); then
    die 'scan=inconclusive (logs missing, no matching hour, read error or time limit)'
fi
printf '%s\n' "$summary"
