# Agent2SSH Native for macOS

原生控制台支持 daemon 0.6.0 的已有主机配置，通过本地 HTTP、SSE 和 WebSocket 连接同一个服务。SSH 由 daemon 执行，终端由 AppKit 和官方 Ghostty VT 1.1.0 渲染。

## 使用

- 主机按分组显示。⌘F 搜索别名、地址、用户名、标签、分组等信息。多个关键词用空格分开，例如“生产 db”。用 ↑ ↓ 选择结果，回车连接。单击主机只选中它，双击会打开终端或回到这台主机最近使用的会话。
- ⌘T 或标签栏的 ＋ 为当前主机再开一个独立的 SSH 终端。也可右键主机选择「在新标签页中连接」。每个标签有独立的 shell、历史输出和输入状态。右键标签可以命名，名称只在该标签存在期间保留。
- ⌘1 至 ⌘9 切换到对应位置，⌘⇧[ 和 ⌘⇧] 循环切换。标签栏右侧的下拉菜单列出全部终端。蓝点表示后台收到新输出。当前标签和底栏显示实际会话目标，浏览左侧主机不改变终端输入目标。
- ⌥⌘S 收起或显示主机侧栏。审批栏默认收起，有新请求会展开，自动展开的面板在待处理请求清空后收起。点击工具栏「审批」或按 ⌥⌘A 可随时查看请求与最近处理记录。切到活动、审计或凭据时终端继续运行。
- 「保持连接」供 daemon 后续执行命令时复用，可在主机栏独立断开。关闭某个终端标签不会断开保持连接，也不会结束其他标签的 SSH 会话。
- 审批显示请求来源、目标、完整命令、风险、有效期和可用的原因及变更编号。批准表示提交决定。审计分别显示授权决定与执行结果，PTY 写入显示为「已送入终端」。
- 审计每次最多查询 50 条，服务端可按主机、来源、授权决定、时间和文字筛选。结果筛选作用于本次返回的记录。用时间范围缩小查询窗口。
- 工具栏提供刷新和暂停、恢复执行。暂停会阻止新的受控请求。终端错误可能出现在握手或发送输入期间。输入被拒绝时，请核对远端当前行，需要时按 Control-C 清除。
- 终端可滚动历史并选区复制。⌘V 按远端终端模式粘贴。未启用括号粘贴时，遇到多行文本会提示。
- 事件流离线时可以手动刷新。重新订阅会补查主机、保持连接、审批和执行状态。活动中标出离线空档，审计提供可追查的记录。若写入回复丢失，控制台显示「结果待确认」并刷新状态。审批可按原请求核对，提交须再次由用户决定。
- 工具栏「设置」和 ⌘, 打开设置。在终端页按 ⌘W 或点标签上的 × 关闭当前标签，关闭后回到上次使用的标签。关闭窗口或按 ⌘Q 会结束所有终端。有活动会话时先确认。远端退出后的标签保留输出，可手动重新连接。

- 「凭据」页显示 daemon 内的凭据库状态。首次设置需输入两遍主密码。已有凭据库可以直接解锁，现有终端继续运行。若解锁回复丢失，窗口会重新检查状态。
- SSH 交互认证期间，或打开「凭据」页时，可查看 daemon 正在等待的提示。确认是自己发起的认证后，手动选择对应提示并输入一次应答。取消仅清除本地输入，提示仍由 SSH 操作处理或等待到期。凭据库的主密码用于本地解锁，SSH 应答用于选中的远端挑战。
- 仅当兼容的 daemon 在 `/health` 声明 `secrets.unlock` 时显示管理控件。兼容的旧构建仍支持原有终端、主机列表、审批和审计。

具备主机管理能力时，主机栏可新增、编辑、删除或导入。表单支持已有私钥路径、密码和持久私钥口令，也可从现有分组、代理及跳板主机中选择。密码与私钥口令独立保留、替换或清除。填写凭据前可在表单内打开凭据库。已打开的终端继续连接页签显示的原地址。修改连接参数前请先断开保持连接。被当作跳板的主机在解除引用后才可改名或删除。发生外部编辑时，窗口显示保存前后的配置供比较。

导入可使用默认 SSH 配置或选择文件，确认后仅添加新别名。指纹警告出现后，选中主机并点击「检查指纹」。核对地址、算法、已保存值及当前值后再确认信任。若确认期间指纹变化，需要重新探测。写入结果待确认时，刷新核对实际状态。

- 「设置 → SSH 密钥」可查看受管密钥、公钥和引用它的主机。可按 daemon 的默认类型生成，也可生成 RSA 密钥。复制私钥文件时可指定新名称，原文件保留。缺少可用公钥时仍可尝试实际连接。同名的私钥或公钥文件会阻止写入。
- 主机表单内可单独「引用文件」或「选用受管密钥」。受管列表也可生成或复制文件，再选回主机表单。写入回复丢失时，窗口会按名称查列表，请核对显示的公钥。
- 加密私钥可在「凭据 → 临时私钥口令」为左栏选中的主机记忆口令。打开新的 SSH 连接验证，需要时可更正。可清除该主机的口令，或确认清除共享 daemon 内的所有临时口令。重启 daemon 也会清空。已打开的终端及保持连接继续使用原会话。主机表单内的持久口令仍可在新连接时使用。
- 在「设置 → 主机分组」按 ID 新增或编辑分组，可设置 `#RRGGBB` 颜色和排序。改名保留成员。删除普通组前会显示受影响主机，确认后这些主机移到默认分组。默认分组可以编辑并始终保留。
- 在「设置 → 代理」维护 HTTP CONNECT 和 SOCKS5。编辑时可以分别保留、替换或清除密码。更改已保存的密码前先解锁凭据库。删除代理前会显示将解除绑定的主机。先断开保持连接，再建立连接可验证新路径。主机表单也可独立选择跳板。
- 在「设置 → SSH 密钥」删除受管副本。先在主机表单解除密钥引用，使用 `~/` 或符号链接指向该密钥也受引用检查。确认后删除受管私钥和同名公钥。若回复丢失，刷新并核对公钥或列表。
- 在「设置 → SSH 信任」可将默认或指定的 OpenSSH 文件导入应用，并查看新增、跳过和冲突数。移除 OpenSSH 记录时输入地址和端口，核对预览的文件、备份和匹配数，再确认。确认会检查文件和目标是否与预览一致。备份写到同目录的 `known_hosts.bak`，请留存用于恢复。应用内的指纹记录继续独立使用。
- 「凭据 → 更改主密码」需先解锁并两次输入新密码。共享 daemon 和已打开的 SSH 会话继续运行。请重新加载仍使用旧凭据状态的客户端，必要时以新主密码解锁。成对恢复改密前的备份需要原主密码。
- 旧 daemon 按 `/health` 中声明的能力显示可用控件，可用 CLI 或现有桌面版处理缺少的入口。写入回复丢失时，界面回查状态，密码仍须从独立的锁定进程核验。


## 在终端中管理文件

- 点标签栏的文件夹或按 ⌘⇧F 打开文件面板。左侧是本机，右侧是当前终端连接的远端。同一主机的多个标签分别记住浏览目录。切换标签后，进行中的传输仍在原标签，可以回去查看进度或取消。
- 输入绝对路径后按回车，或双击目录。远端初始位置由 SFTP 服务报告。Shell 有发送 OSC 7 的目录提示时，可点「终端目录」打开它。选定远端文件后，在菜单中点「插入路径到终端」，可把转义后的路径放入当前输入位置，随后由你决定如何使用。
- 用列表的多选后点「上传」或「下载」，也可右键单个项目。新目录整棵复制，包括空子目录。目录重名时需要选另一个目标或先改名。常规文件重名会确认是否覆盖。覆盖保留目标文件原有的读、写和执行权限。远端服务需支持 OpenSSH 原子替换扩展。单文件下载上限为 100 MiB。同一标签一次运行一个批次，取消只停止未完成的工作。 批量或整目录传输触发执行限额时，面板会显示当前文件和等待时间，等限流窗口过去后继续原步骤。单步最多等待三次，每次最多五分钟。等待中可立即取消，已完成的文件保留。传输结果未知、连接中断和目标冲突都需要刷新核对。
- 两侧可按文件名筛选。「…」都可新建目录、重命名、永久删除和显示隐藏文件。删除带内容的目录会确认。移除符号链接只移除链接本身，复制只接受常规文件和目录。本机文件双击会交给系统默认应用。
- 文件面板需要在 `/health` 声明 `sftp.terminal` 的 daemon。远端操作沿用执行门禁、审批和审计。关闭终端、修改主机连接信息或重启 daemon 后，需用新连接管理远端文件。结果待确认时，刷新目录核对目标。目录传输中断时，已完成的文件和已创建的子目录会保留。

## 构建和验证

需要 macOS、Swift 6.2 或更高版本、仓库锁定的 Rust 工具链和 Python 3。以下命令从仓库根目录运行。

```sh
swift test --package-path apps/macos --disable-automatic-resolution
apps/macos/scripts/build-app.sh release
app="$PWD/apps/macos/.build/Agent2SSH Native.app"
codesign --verify --deep --strict "$app"
apps/macos/scripts/smoke.py --app "$app"
apps/macos/scripts/smoke.py --app "$app" --faults
python3 -B apps/macos/scripts/sftp-smoke.py --app "$app"  # Python 需已安装 websocket-client
/usr/bin/python3 -B apps/macos/scripts/host-smoke.py --app "$app"
/usr/bin/python3 -B apps/macos/scripts/key-smoke.py --app "$app"
apps/macos/scripts/smoke.py --app "$app" --ui
```

Release 包提供匹配的 `agent2ssh` 和 `agent2ssh-daemon`，以及本地 ad hoc 签名。SwiftPM 使用 `Package.swift` 中固定下载地址与 SHA-256 验证官方 XCFramework。应用附带 [Ghostty MIT 许可](LICENSE-Ghostty.txt)。普通 Swift 测试会跳过真实进程套件。冒烟脚本使用系统 OpenSSH、高位回环端口、一次性密钥与配置目录。故障套件仅在回环中断 SSE 或丢弃真实 daemon 的回复，核对审批补拉、gate 和主机写入回查、实际请求次数、只允许人工操作的策略和热更新限流。主机专项脚本另外覆盖全字段、导入、加密私钥口令与 SSH 指纹轮换。密钥专项脚本用真实 SSH 验证生成、复制、引用、错误口令更正、逐台驱逐、全清与 daemon 重启。

在干净检出上复演 GitHub Actions 的 macOS 原生任务。

```sh
output="$(mktemp -d)"
apps/macos/scripts/verify-release.sh "$output" "$(git rev-parse HEAD)"
```

输出包含 arm64 ZIP、构建版本、验签记录、应用主程序与侧车 SHA-256、ZIP SHA-256 和覆盖说明。将 ZIP 解压到隔离测试账号的 `~/Applications/`，使用 Finder 打开 `Agent2SSH Native.app`。升级和回退时先关闭原生窗口，再替换应用包。窗口会提示活动 SSH 终端受影响。CLI 和 Tauri 继续使用同一个 daemon。卸载时移除原生应用包，保留共享配置目录和凭据。签名属于本地 ad hoc 签名，Finder、输入法和真实 Keychain 需要真机验收。

`--ui` 启动独立测试 bundle。选中 `poc` 后打开终端。可执行 `echo A2S_POC_ALLOW` 后批准，再执行 `echo A2S_POC_DENY` 后拒绝。在 `poc` 用 ⌘T 新开一个标签，再双击 `poc-b`。在三处分别执行 `echo $$` 核对独立 shell，来回切换并关闭其中一个，确认其他会话的远端进程和输出保留。审批夹具有效期为 8 秒。关闭应用后，脚本会验证测试 daemon 仍然在线，然后清理测试进程与临时目录。每次都用此脚本启动测试实例，退出后按 PID 停止访问辅助功能，避免应用以普通用户配置重开。

使用实际的多轮 SSH 认证夹具复验凭据功能。安装依赖到一次性 Python 虚拟环境后运行下列命令。脚本同时启动高位回环 OpenSSH，在真实 PTY 上确认解锁前后仍是同一个远端 shell。

```sh
python3 -m venv /tmp/agent2ssh-credential-venv
/tmp/agent2ssh-credential-venv/bin/pip install paramiko websocket-client
/tmp/agent2ssh-credential-venv/bin/python apps/macos/scripts/credential-smoke.py --app "$app"
/tmp/agent2ssh-credential-venv/bin/python apps/macos/scripts/terminal-smoke.py --app "$app"
/tmp/agent2ssh-credential-venv/bin/python apps/macos/scripts/management-smoke.py --app "$app"
```

终端协议夹具核对原始 PTY 字节、实际执行次数、授权文本与审计。它覆盖控制查询、普通及括号粘贴、跨帧中文、批准、拒绝、超时，以及同帧中的批准和拒绝。当前 daemon 以 `terminal_send` 和 `submitted` 记录写入，并保留人工与规则的决定。控制台也兼容旧版的终端审计字段。

普通冒烟脚本的临时 `security` 替身拒绝所有 Keychain 操作。凭据夹具的替身只在测试目录内保存和读取合成的自动解锁数据。系统 Keychain 验收需在隔离 macOS 用户下单独进行。

M5 专项覆盖本地实际代理与跳板路径、受管副本引用、临时 HOME 内的 OpenSSH 信任文件、两进程旧密钥拦截和成对恢复。可用 `--legacy-app` 传入 M4 包，检查改密后的空库阻止 M4 旧进程首次保存。真实系统验收需从独立 macOS 测试账号启动应用和专用 profile，先用合成 Keychain 条目测试显式解锁、启停自动解锁和改密，再用该账号的临时 SSH 文件核对预览、确认、另一端口保留和备份恢复。

## 本地服务

`AGENT2SSH_CONFIG_DIR` 默认是 `~/.agent2ssh`，`AGENT2SSH_DAEMON_ADDR` 默认是 `127.0.0.1:7722`。连接前校验健康响应、配置目录、PID 记录、CLI 状态和 daemon 版本。出现冲突时可在窗口底部查看诊断。关闭应用不停止共享 daemon。服务重启后可按「刷新」恢复发现，重新打开终端会新建 PTY。

## 实测终端输入法

通过 `smoke.py --ui` 打开 `poc`，先在 ABC 输入源下运行以下命令。脚本从远端 PTY 读取原始字节并输出十六进制。

```sh
python3 - <<'PY'
import os
import termios
import tty

with open("/dev/tty", "rb", buffering=0) as terminal:
    fd = terminal.fileno()
    previous = termios.tcgetattr(fd)
    try:
        tty.setraw(fd)
        print("READY. Press Control-] to stop.", end="\r\n", flush=True)
        while chunk := os.read(fd, 256):
            before, stop, _ = chunk.partition(b"\x1d")
            if before:
                print(before.hex(" "), end="\r\n", flush=True)
            if stop:
                break
    finally:
        termios.tcsetattr(fd, termios.TCSADRAIN, previous)
PY
```

1. 聚焦终端后切到微信拼音中文模式，输入 `zhongwen`。候选应显示在光标附近，预编辑与 Esc 取消均应产生零字节。
2. 再输入 `zhongwen` 后按 1，核对只收到一次 `e4 b8 ad e6 96 87`。单独按 Return 应收到一次 `0d`。
3. 候选打开时试用方向键和退格，应产生零字节。恢复 `zhongwen` 后按空格，核对中文只提交一次。连续输入四行复查。
4. 候选关闭后按 Control-C，核对 `03`。切回 ABC，`abc`、退格、左方向键应分别产生 `61 62 63`、`7f` 和 `1b 5b 44`。
5. 保持选中微信拼音，重新打开终端并用相同探针复查首次输入。测试候选、取消、提交和独立回车。
