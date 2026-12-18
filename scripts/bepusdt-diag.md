# BEpusdt 生产只读排查

## 安装一次

1. 用现有管理员上传方式把同目录的 `diagnose-bepusdt-bsc.sh` 放到生产服务器 `/root/diagnose-bepusdt-bsc.sh`。例如管理员平时可使用 root SSH 时，在项目目录的 PowerShell 运行 `scp .\scripts\diagnose-bepusdt-bsc.sh root@167.160.90.42:/root/`。也可以用服务器管理面板上传。
2. 在服务器 root 终端运行以下命令。安装器按 `4040->8080/tcp` 选择容器。如果端口不同或有多个候选，在 `--install` 后加实际容器名。后续重建容器并改名时，用新名字重新执行安装即可。

```sh
sed -i 's/\r$//' /root/diagnose-bepusdt-bsc.sh
bash /root/diagnose-bepusdt-bsc.sh --install
printf '%s\n' status | sudo -u ray sudo -n -- /usr/local/sbin/bepusdt-diag
```

最后一行应显示容器状态和 `bsc_rpc_endpoint`。宿主机上的诊断进程将容器的 `/var/lib/bepusdt` 设置为自身的根目录，使用 SQLite 只读连接查询 `sqlite.db` 及其 WAL。

## 接入现有 SSH 入口

在现有受限入口中任选一种接法。保留当前 root 会话，用第二个终端验证。

**现有入口是 shell 分发脚本时**，在它对 `SSH_ORIGINAL_COMMAND` 做命令分发之前、现有身份和来源检查之后，加入以下分支。此分支接收完整的原始 SSH 命令。

```sh
case "${SSH_ORIGINAL_COMMAND-}" in
    'diag bepusdt '*) exec /usr/local/sbin/bepusdt-diag --ssh ;;
esac
```

**通过 authorized_keys 直接调用已有可执行文件时**，也可以只编辑 `ray_readonly_key.pub` 对应公钥行的 `command="..."` 字段。在原有可执行文件绝对路径前加 `/usr/local/sbin/bepusdt-diag --ssh `。例如原值 `command="/usr/local/sbin/existing-dispatcher"`，新值为 `command="/usr/local/sbin/bepusdt-diag --ssh /usr/local/sbin/existing-dispatcher"`。示例里的 `existing-dispatcher` 应取服务器上的实际路径。保留原参数、公钥和该行的 SSH 限制选项。原命令包含管道、变量展开、额外鉴权或其他 shell 逻辑时，使用上面的分发脚本接法。

在项目机器的 PowerShell 验证原命令和新命令都能使用。

```powershell
$key = "$HOME/.ssh/ray_readonly_key"
ssh -T -o IdentitiesOnly=yes -i $key ray@167.160.90.42 'diag status'
ssh -T -o IdentitiesOnly=yes -i $key ray@167.160.90.42 'diag bepusdt status'
```

## 排查订单

`order 商户订单号 [TxID]` 查询 BEpusdt 的订单和回调字段，可用于不同网络的订单。可选的 TxID 参数使用 `0x` 开头的 64 位十六进制哈希。`scan 付款时间戳 区块号` 汇总付款所在小时的 BSC 任务日志，时间使用容器时区。以下为本次订单的命令。

```powershell
ssh -T -o IdentitiesOnly=yes -i $key ray@167.160.90.42 'diag bepusdt order 2026111918571479361 0x924c426a39b194e8222974633df0602cc9eb317b8b51234ea0de8e86729a8afb'
ssh -T -o IdentitiesOnly=yes -i $key ray@167.160.90.42 'diag bepusdt scan 1795085931 134491375'
```

- `tx_matches(total,this_order)` 的 `(0, 0)` 表示数据库里查不到这个哈希。`(1, 0)` 表示它记在另一笔订单上。`(1, 1)` 表示它记在当前订单上。
- `status=1` 表示等待支付，`2` 已确认，`3` 已过期，`4` 已取消，`5` 等待链上确认，`6` 确认失败。`notify_num=0` 表示记录的回调次数为零。
- `bsc_rpc_endpoint` 只显示已知默认节点类别、`custom` 或 `unset`。`bsc_subscription_mentions` 统计同一行同时包含 BSC 和付费提示的次数，`bsc_ranges_covering_payment_block` 统计任务日志中覆盖付款区块的范围记录。
- `scan=inconclusive` 表示缺少该时段记录、读日志失败或超出限额。计数只反映现存日志，轮转可能只保留了某个小时的一部分。

## 撤销

先恢复原 SSH 入口，再以 root 执行 `rm -f /etc/sudoers.d/bepusdt-diag /usr/local/sbin/bepusdt-diag /etc/bepusdt-diag-container`。
