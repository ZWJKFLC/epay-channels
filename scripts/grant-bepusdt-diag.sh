#!/bin/bash
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
umask 077

entry=/usr/local/sbin/sub2api-diag
original=$entry.before-bepusdt
diag=/usr/local/sbin/bepusdt-diag
marker='# Managed by grant-bepusdt-diag.sh v1'
fail() { printf '%s\n' "$*" >&2; exit 1; }
[[ $EUID == 0 ]] || fail 'Run as root.'
[[ $# == 0 || ( $# == 1 && $1 == --revoke ) ]] || fail 'Usage: grant-bepusdt-diag.sh [--revoke]'
exec 9>/run/grant-bepusdt-diag.lock
flock -x 9

trusted_executable() {
    [[ -f $1 && -x $1 && ! -L $1 && $(stat -c %u "$1") == 0 ]] || fail "Expected a root-owned executable: $1"
    (( (8#$(stat -c %a "$1") & 022) == 0 )) || fail "Unsafe write permissions: $1"
}
check_status() {
    if sudo -u ray -- test -x "$entry"; then
        sudo -u ray -- env SSH_ORIGINAL_COMMAND='diag bepusdt status' "$entry"
    else
        sudo -u ray -- sudo -n -- "$entry" bepusdt status
    fi
}
trusted_executable "$entry"
if grep -Fxq "$marker" "$entry"; then
    trusted_executable "$original"
    if [[ ${1-} == --revoke ]]; then
        mv -fT -- "$original" "$entry"
        echo 'Original SSH dispatcher restored.'
        exit 0
    fi
    printf '%s\n' 'Already installed. Checking the ray access path.'
    check_status
    exit 0
fi
[[ ${1-} != --revoke ]] || { echo 'Dispatcher has no BEpusdt grant.'; exit 0; }
trusted_executable "$diag"
[[ ! -e $original && ! -L $original ]] || fail "Previous backup exists; refusing to replace it: $original"
grep -Fq 'inspect ROLE | top ROLE' "$entry" || fail 'Unexpected dispatcher contents.'

stage=$(mktemp "${entry}.stage.XXXXXXXX")
trap 'rm -f -- "$stage"' EXIT
cat > "$stage" <<'WRAPPER'
#!/bin/bash
# Managed by grant-bepusdt-diag.sh v1
set -eu
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
original=/usr/local/sbin/sub2api-diag.before-bepusdt
diag=/usr/local/sbin/bepusdt-diag

forward() { exec "$original" "$@"; }
if [[ $EUID == 0 ]]; then
    case ${SUDO_USER-root} in ray|root) ;; *) forward "$@" ;; esac
elif [[ $(id -un) != ray ]]; then
    forward "$@"
fi

# sshd supplies the original command. A sudo dispatcher may instead pass parsed argv.
case ${SSH_ORIGINAL_COMMAND-} in
    'diag bepusdt '*) request=${SSH_ORIGINAL_COMMAND#diag bepusdt } ;;
    '')
        case ${1-} in
            diag) [[ ${2-} == bepusdt ]] || forward "$@"; shift 2 ;;
            bepusdt) shift ;;
            *) forward "$@" ;;
        esac
        request="$*" ;;
    *) forward "$@" ;;
esac
[[ ${#request} -le 240 && $request != *$'\n'* && $request != *$'\r'* ]] || exit 2
if [[ $EUID == 0 ]]; then
    exec "$diag" <<< "$request"
fi
exec sudo -n -- "$diag" <<< "$request"
WRAPPER
/bin/bash -n "$stage"
chmod --reference="$entry" "$stage"
chown --reference="$entry" "$stage"
# A hard link preserves the original executable, mode, and owner for rollback.
ln -- "$entry" "$original"
if ! mv -fT -- "$stage" "$entry"; then
    rm -- "$original"
    fail 'Dispatcher installation failed.'
fi
if ! check_status; then
    mv -fT -- "$original" "$entry"
    fail 'Read-only status check failed; restored original dispatcher.'
fi
echo 'Installed BEpusdt read-only diagnostics for ray.'
