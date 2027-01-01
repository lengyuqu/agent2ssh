# Agent2SSH Native 本地升级与回退

`native-local-upgrade.py` 适用于 macOS 上同一个用户的现有 Agent2SSH Native 安装，需要 Python 3.11 或更新版本和可写的应用目录。操作已解包的 `.app`，检查 bundle ID、版本、构建号、运行系统、资源、arm64 助手清单和文件身份。新包须包含 `NativeInstaller`，已有旧包可以缺少它和 `NativeUpdateChannel`。沿用 `build-app.sh` 产出的本机包及其 ad hoc 签名处理。

## 预检和替换

显式填写候选包、当前安装、配置目录、待创建的备份目录和本地 daemon 地址。备份父目录须归当前用户所有且为 `0700`，应用、候选、配置与备份不能互相包含。版本和构建号填写候选包应有的值。相同版本及构建号允许更新到文件身份不同的本机构建。

```bash
python=python3
upgrade=apps/macos/scripts/native-local-upgrade.py
candidate='/absolute/path/to/candidate/Agent2SSH Native.app'
installed='/absolute/path/to/current/Agent2SSH Native.app'
profile='/absolute/path/to/agent2ssh-profile'
snapshot='/absolute/path/to/private-backups/snapshot-001'
address='127.0.0.1:7722'
version='0.7.8'
build='1'

common=(--installed "$installed" --config-dir "$profile" --backup-dir "$snapshot" --daemon-addr "$address")
release=(--app "$candidate" --version "$version" --build "$build")

"$python" "$upgrade" preflight "${common[@]}" "${release[@]}"
```

预检只收集证据，退出 `0` 代表离线操作条件通过，退出 `1` 时查看 JSON `blockers`。`daemon` 提供 PID、启动时间、二进制映射的路径和 inode、监听与 `/health` 信息，以及 PTY、常驻、SSH 连接、任务、审批、传输、转发、剧本计数。`null` 表示相应活动无法确认。服务声明 `sessions.usage` 时，预检会按 ID 合并常规会话、交互终端和等待启动的会话，独立文件连接计入 SSH 连接。旧 daemon 缺少 `instance_id` 时仍报告可读取的证据，状态保持 `unverified`。预检的在线报告是瞬时观察，停机或替换前须安排停止接收新工作。

使用应用自身退出流程及已有 daemon 停止流程。退出后重新预检，随后备份和替换。

```bash
"$python" "$upgrade" preflight "${common[@]}" "${release[@]}"
"$python" "$upgrade" backup "${common[@]}" "${release[@]}"
"$python" "$upgrade" swap "${common[@]}" "${release[@]}"
```

`backup` 将旧应用与配置复制到私有快照，核对内容再发布 `Previous.app`、`profile/` 和 `receipt.json`。配置快照可能包含凭据和密钥，保存在原机私有目录。外部文件和系统钥匙串不属于此快照。`swap` 绑定备份中的候选、旧应用、配置、地址和助手 inode，先在安装目录同卷暂存，再使用 macOS 原子目录交换。交换后若复验失败且仍可确认离线，会把刚替出的旧应用原子交换回原位，并返回非零。若应用或 daemon 已重新出现，保留旧应用暂存目录并在 JSON 返回 `recovery_stage`，继续操作前先确认退出和进程身份。

启动应用和 daemon 后运行以下命令。

```bash
"$python" "$upgrade" verify "${common[@]}"
```

`verify` 校验安装包来自当前快照，报告助手的 SHA-256、设备和 inode。有本地 daemon 时核对实际 PID、监听、配置和活动。旧 MCP/CLI 若仍映射旧 inode，报告进程 PID 和路径，由操作者在所属客户端重载并再次验证。离线 `verify` 也可核验文件，此时 JSON 的 `daemon.state` 为 `offline`。

## 回退

应用和 daemon 正常退出、配置及地址确认后，使用相同快照回退应用。

```bash
"$python" "$upgrade" rollback "${common[@]}"
"$python" "$upgrade" verify "${common[@]}"
```

`rollback` 使用私有快照恢复应用，当前配置及备份配置均保留。需要恢复配置时，由操作者确认快照及期间发生的配置变更。若交换命令被意外中断，先用 `verify` 读实际安装状态；已有快照和任何遗留的同卷暂存目录可供确认和恢复。所有命令都需要明确的目标路径，不负责启动、停止服务或自动重载客户端。

## 隔离复跑

```bash
python3 -B apps/macos/scripts/m11-03-live.py --app "$candidate" --baseline "$previous_bundle"
```

`--baseline` 可选，省略时从候选复制一个缺少旧版更新字段和助手的对照包。测试使用临时应用目录、独立 HOME 和 profile、回环 daemon 及合成数据，无需 GUI 授权。覆盖预检、私有备份、版本和状态冲突、活动拒绝、交换后的失败回退、旧 MCP 映射与显式回退。
