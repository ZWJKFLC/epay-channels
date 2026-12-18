#!/bin/bash
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
umask 077

die() { echo "$*" >&2; exit 1; }
[[ $EUID == 0 ]] || die 'Run as root.'
[[ $# == 0 || ( $# == 1 && $1 == --revoke ) ]] || die 'Usage: grant-epay-diag.sh [--revoke]'
target=/usr/local/sbin/bepusdt-diag
exec 9>/run/grant-epay-diag.lock
flock -x 9
[[ -f $target && ! -L $target && $(stat -c %u "$target") == 0 ]] || die 'Expected root-owned bepusdt-diag.'
(( (8#$(stat -c %a "$target") & 022) == 0 )) || die 'Unsafe bepusdt-diag permissions.'
stage=$(mktemp "${target}.epay.XXXXXXXX")
trap 'rm -f -- "$stage"' EXIT

# Insert only into the validated stdin dispatcher, preserving other installed commands.
python3 -I - "$target" "$0" "$stage" "${1-install}" <<'PY'
from pathlib import Path
import sys

target, installer, stage = map(Path, sys.argv[1:4])
text = target.read_text()
start = '# BEGIN epay diagnostics\n'
end = '# END epay diagnostics\n'
if text.count(start) != text.count(end) or text.count(start) > 1:
    sys.exit('Unexpected installed diagnostic markers')
if start in text:
    before, _, after = text.partition(start)
    _, found, after = after.partition(end)
    if not found:
        sys.exit('Invalid diagnostic marker order')
    text = before + after
anchor = 'case "${1-}" in\n    status)'
if text.count(anchor) != 1:
    sys.exit('Unsupported bepusdt-diag dispatcher version')
if sys.argv[4] == 'install':
    payload = installer.read_text().split(start, 1)[1].split(end, 1)[0]
    text = text.replace(anchor, start + payload + end + anchor)
stage.write_text(text)
PY
bash -n "$stage"
if [[ $# == 0 ]]; then
    bash "$stage" <<< 'epay-channels' >/dev/null
    bash "$stage" <<< 'epay-order 0000000000000000000' >/dev/null
fi
chown --reference="$target" "$stage"
chmod --reference="$target" "$stage"
mv -fT -- "$stage" "$target"
if [[ $# == 0 ]]; then
    echo 'Installed and verified: diag bepusdt epay-order ORDER_ID | diag bepusdt epay-channels'
else
    echo 'Epay diagnostic commands revoked.'
fi
exit 0

# BEGIN epay diagnostics
case "${1-}" in
    epay-order) [[ $# == 2 && $2 =~ ^[0-9]{1,19}$ ]] || usage ;;
    epay-channels) [[ $# == 1 ]] || usage ;;
esac
if [[ ${1-} == epay-order || ${1-} == epay-channels ]]; then
    exec timeout -k 2 20 docker exec -i -u www-data -w /opt/epay epay-php timeout -k 1 15 php -d display_errors=0 -d log_errors=0 -- "$@" <<'PHP'
<?php
$phase = 'config';
try {
    require '/opt/epay/config.php';
    $prefix = $dbconfig['dbqz'];
    if (!is_string($prefix) || !preg_match('/\A[A-Za-z0-9_]+\z/', $prefix)) {
        throw new RuntimeException();
    }
    $phase = 'connect';
    $dsn = sprintf('mysql:host=%s;port=%d;dbname=%s;charset=utf8mb4', $dbconfig['host'], $dbconfig['port'], $dbconfig['dbname']);
    $pdo = new PDO($dsn, $dbconfig['user'], $dbconfig['pwd'], [
        PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION,
        PDO::ATTR_TIMEOUT => 4,
        PDO::ATTR_EMULATE_PREPARES => false,
        PDO::MYSQL_ATTR_MULTI_STATEMENTS => false,
    ]);
    $phase = 'read-only transaction';
    $pdo->exec('START TRANSACTION READ ONLY');
    $phase = 'query';
    if ($argv[1] === 'epay-order') {
        $sql = "SELECT o.trade_no, o.status, o.money, o.realmoney, o.addtime, o.endtime,
                       o.notify AS merchant_notify, o.notifytime AS merchant_notifytime,
                       o.channel, t.name AS payment_type, c.plugin,
                       IF(COALESCE(o.api_trade_no,'')='',0,1) AS has_api_trade_no
                FROM `{$prefix}_order` o
                LEFT JOIN `{$prefix}_type` t ON t.id=o.type
                LEFT JOIN `{$prefix}_channel` c ON c.id=o.channel
                WHERE o.trade_no=? LIMIT 1";
        $stmt = $pdo->prepare($sql);
        $stmt->execute([$argv[2]]);
        $result = ['order' => $stmt->fetch(PDO::FETCH_ASSOC) ?: null];
    } else {
        $sql = "SELECT c.id, c.status AS channel_enabled, t.name AS payment_type, t.status AS type_enabled
                FROM `{$prefix}_channel` c LEFT JOIN `{$prefix}_type` t ON t.id=c.type
                WHERE c.plugin='bepusdt' ORDER BY c.id";
        $result = ['channels' => $pdo->query($sql)->fetchAll(PDO::FETCH_ASSOC)];
    }
    $pdo->exec('ROLLBACK');
    echo json_encode($result, JSON_THROW_ON_ERROR), PHP_EOL;
} catch (Throwable $error) {
    file_put_contents('php://stderr', 'Epay diagnostic failed at ' . $phase . ' (code ' . (int)$error->getCode() . ").\n");
    exit(1);
}
PHP
fi
# END epay diagnostics
