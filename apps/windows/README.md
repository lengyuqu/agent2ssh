# Agent2SSH Native for Windows · W9

Win11 x64 原生控制台。WinUI 3 提供窗口和输入法宿主，Ghostty VT 1.1.0 维护屏幕和输入模式，Win2D 绘制网格。启动进入离线样例，打开「主机」「审批」或「活动」时才发现本地 daemon，必要时使用包内版本启动。打开远端终端后，**输入会真实发送给 SSH 主机**。

**W9 为隔离测试版。** 主机和凭据管理、终端文件管理均依据 daemon 在 `/health` 声明的能力启用。终端文件管理需要 `sftp.terminal`。旧进程也可能报告版本 0.6.0，复用时请核对其构建来源。

## 多标签 SSH 终端

- 「打开终端」和双击主机回到该主机最近使用的活动标签。选中主机后点「新建标签」总是打开一个独立会话，同一台主机可以有多个标签。终端的「＋」或 Ctrl+Shift+T 可再开当前主机；在离线样例打开主机选择。
- 每个标签记住其活动窗格。点击标签或按 Ctrl+Tab / Ctrl+Shift+Tab 切换。后台继续接收输出，未读标签显示圆点。切换时取消输入法的未提交预编辑，远端已收到的半行仍留在原 Shell。
- 标签的「×」关闭整组窗格，随后回到最近使用的标签。关闭窗口会确认并结束窗口内所有 SSH 终端，共享 daemon 继续运行。

2026-12-18 在 Win11 x64 的真实 SSH 夹具通过多标签专项。同主机双开获得不同 PTY ID 和 Shell PID，两个 Shell 的状态互相独立。切到其他标签时，原会话继续接收超过 2 MiB 的输出。缩放后从主机列表返回时，远端 `stty size` 与当前网格一致。实测取消关闭、关闭后台或当前标签，以及关闭窗口后的 PTY 注销。

## 终端分屏

- 终端工具栏「分屏」可向右或向下拆分当前窗格，快捷键为 Ctrl+Shift+D 和 Ctrl+Shift+E。默认打开当前主机的新 SSH 会话。要在同一个标签中连接另一台主机，先去「主机」选中它，再用「在分屏中打开」。分屏可以嵌套，拖动分隔线可调整大小。
- 点击终端正文、窗格标题，或按 Ctrl+Alt+← / Ctrl+Alt+→ 切换活动窗格。终端输入、粘贴、诊断和 SFTP 面板跟随活动窗格。每个窗格保留自己的 PTY、Shell、滚动历史和文件目录；已发起的传输继续在原连接上进行。
- 窗格的「×」和 Ctrl+Shift+W 关闭一个窗格，其余会话继续运行。工具栏「断开」保留该窗格的最后画面。

2026-12-18 在 Windows 11 x64 Build 26300 使用两个隔离 OpenSSH 服务端验证。一个标签内连接同主机两个会话和另一主机的第三个会话，验证两种分屏、拖动、各自的 PTY 行列和后台输出。上传及下载中途切换窗格，文件 SHA-256 与源一致，SSH 登录数未因文件传输增加。实测关闭相邻窗格、关闭活动窗格和关闭整组，保留的会话可继续输入。

## 终端内 SFTP

- 打开 SSH 终端后，点终端工具栏的「文件」或按 Ctrl+Shift+F。面板同时显示 Windows 本地和远端目录，可以输入路径、筛选、显示隐藏项、浏览和刷新。远端 Shell 已通过 OSC 7 报告工作目录时，可以直接打开该目录。
- 选择文件或目录后可上传、下载，也可以新建目录、重命名和删除。支持递归上传和下载。覆盖文件前会提示确认。单个下载文件沿用 daemon 的 100 MiB 上限。
- 每个窗格独立记录本地和远端目录、选择及传输进度。传输启动后沿用原窗格认证过的 SSH 连接和已选路径。切换窗格可以浏览其他主机，切回可查看原传输进度或取消。关闭原窗格会请求取消该窗格进行中的传输。

2026-12-18 在 Win11 x64 Build 26300 用真实 WinUI 窗口和两个隔离 OpenSSH 服务端通过上传、下载和切页测试。两次传输都在中途切换主机标签，完成后文件落在原目标，SHA-256 与源文件一致，服务端日志无新增 SSH 登录。同时验证了同主机双标签的目录隔离、递归传输、远端新建目录、改名、删除和取消上传后没有生成目标文件。

## 主机与凭据管理

- 「主机」可新增、编辑、删除、导入 OpenSSH 配置和核对指纹。使用表单填写登录参数、引用现有私钥或选择受管密钥，也可以配置分组、代理和跳板。密码和持久私钥口令各自支持保留、替换和清除。
- 「保持连接」单独供 daemon 复用。修改已有保持连接的主机参数前，请先解除保持。改名或删除正在被用作跳板的主机前，先处理引用它的主机。
- 「管理 → 凭据」可设置、解锁和更改主密码。SSH 正在等待交互认证时，「管理」显示提示数。选择对应的提示后输入一次应答。临时私钥口令支持按主机记忆、清除及全部清空，供之后新建的连接使用。
- 「管理 → SSH 密钥」可查看路径和公钥，生成 Ed25519 或 RSA，或从文件导入受管副本。删除前先解除引用。分组和 HTTP CONNECT、SOCKS5 代理也可在管理页维护。
- 「管理 → SSH 信任」可先预览 OpenSSH 信任导入。移除系统记录时先核对主机、端口、匹配数、文件和备份路径。主机指纹变化时，从主机页查看当前值和旧值，核实后再明确确认。
- 保存主机时 daemon 比对打开表单时读到的配置。响应丢失时显示待确认，并在关闭表单后回读配置。

2026-12-18 在 Win11 x64 的隔离夹具通过主机与凭据专项。WinUI 从空配置新增主机后打开真实 PTY，并从 SSH 服务端回读命令结果。实测覆盖加密私钥的临时和持久口令、主密码修改、HTTP CONNECT、SOCKS5、跳板、多轮交互认证，以及轮换指纹后确认并重连。OpenSSH 信任预览和导入使用临时文件。系统 `known_hosts` 的实际移除待独立 Windows 账号复验。

## W4 审批、活动与审计

- 「审批」接收当前终端及其他 daemon 客户端的请求，显示完整命令、目标、来源、有效期及请求提供的风险、原因和变更号。点击批准或拒绝后回查状态，在「最近决定」查看终态。
- 「审批与执行状态」可以暂停、恢复并附原因。「活动」显示本窗口终端及实时 daemon 事件。事件流断开时标记空档，退避重连并补查审批和执行状态。「刷新状态」立即读取快照，「重新发现」核对服务实例。
- 「活动」下的「审计」查询最近 50 条，可输入精确的主机别名。每行显示授权决定及执行结果。PTY 成功写入显示「已送入终端」。单次 exec 有退出状态时显示退出码。
- 写入回复丢失时回查 daemon。窗口在确认状态前禁用该审批或执行开关，写入没有自动重试。daemon 更换后清理旧快照和事件，终端由用户重新打开。

2026-12-17 在 Windows 11 x64 Build 26300 上验证 W4 Release 目录包。真实窗口覆盖本窗口 PTY、独立 exec、批准、拒绝、过期、重复点击、他端决定、执行开关与审计筛选。隔离代理切断事件流后，审批补查与去重通过。代理分别丢弃批准和暂停的实际回复，回查结果与 daemon 一致，两条路由各收到一次 POST。daemon 重启后能重新发现，窗口退出后共享 daemon 仍健康。独立目录冒烟、W3 完整无窗口矩阵和切页继续接收超过 2 MiB 的实窗回归均通过。其他机器、不同缩放与输入法，以及同机 Tauri 性能对照有待验证。

## W3 远端终端

1. 保留整个发布目录及 `tools/`。在现有 Agent2SSH 中准备已能通过密钥认证的主机。首次验证建议直接用下方隔离测试。
2. 点击「主机」，按别名、地址、用户或标签搜索。单击只选中主机。重新选择已有会话的主机可返回同一 PTY，新建入口随执行状态暂停或恢复。标为保留连接的条目另行显示。
3. 「活动」显示当前标签的状态、终端 ID 和接收量。「终端」回到当前会话。远端模式没有本地回显和按键日志，可用 Shift 拖选或点击「本地选区」临时覆盖远端鼠标模式。
4. 输入报错时先核对远端命令行，分次键入的文字可能还留在原来的 Shell 中。

`Daemon/DaemonClient.cs` 调用同目录包的 CLI，检查状态、锁和监听情况，核对健康响应的版本、PID 和配置目录。发现等待最多 30 秒。默认回环地址为 `127.0.0.1:7722`，沿用 `AGENT2SSH_CONFIG_DIR` 和 `AGENT2SSH_DAEMON_ADDR`。HTTP 与 WS 使用 Bearer 头。只读查询遇到 401 允许重新发现，终端和输入不自动重放。

`Daemon/PtySession.cs` 对每个 PTY 新建 WebSocket 和有界发送队列。二进制分片直接顺序送入 VT，控制消息收齐后解析。connected 后同步实际行列，尺寸单独合并。按键、已提交文本、粘贴、协议回复分别保持消息边界。收到 shutdown 后停发、继续排空输出。接收循环先完成 VT 处理，再读取下一批。UI 只合并绘制，关闭后废弃旧队列。

## 隔离复验

从仓库根按下文构建 `$package`。需要 PowerShell 7.3+、WSL2 Ubuntu、非 root 用户、可访问 Windows 临时目录及回环转发。Linux 端需有 OpenSSH server、ssh-keygen、Bash、Python 3、vim、tmux 和 less。测试脚本使用单独配置、两个别名、一次性密钥及高位端口，不停用现有服务。Linux 夹具优先读取 `/usr/sbin/sshd`，也支持在 Ubuntu 26.04 x64 把同发行版的 openssh-server 和 libwrap0 用 `dpkg-deb -x` 解到 `~/.cache/agent2ssh-w3/`。不需要启动系统 sshd 服务。

若本机 Docker 可用，添加 `-Container` 在临时容器里运行夹具。W4 窗口故障测试还需要 Windows 端的 `python.exe`。

```powershell
# 使用真实 WinUI 窗口，运行时保持窗口位于前台
./apps/windows/scripts/test-pty.ps1 -Package $package -Window
# 只验证传输、终端和重启，不作为审批验收
./apps/windows/scripts/test-pty.ps1 -Package $package -ViewOnly
# 完整矩阵，包括独立 HTTP 审批客户端
./apps/windows/scripts/test-pty.ps1 -Package $package
# W4 真实窗口及断流、丢回复、重新发现
./apps/windows/scripts/test-pty.ps1 -Package $package -Review -Container
# W5 连续 20 轮 WinUI 终端生命周期及 Tauri 切回验收
./apps/windows/scripts/test-pty.ps1 -Package $package -Lifecycle -Container -TauriExecutable $tauriExe
# W7 同主机双开、后台接收和关闭隔离
./apps/windows/scripts/test-pty.ps1 -Package $package -Tabs -Container
# W8 双主机 SFTP 上传、下载、切页及取消
./apps/windows/scripts/test-pty.ps1 -Package $package -SftpTabs -Container
# W9 同标签双向分屏及 SSH、SFTP、关闭隔离
./apps/windows/scripts/test-pty.ps1 -Package $package -Splits -Container
```

`-Lifecycle` 需要交互式桌面、同基线的 Tauri Release 和空闲的回环端口 7722。W7 起，脚本检查重选同一主机、取消关页、独立关闭、旧 PTY 注销和其他 PTY 的远端命令结果。窗口退出后核对共享 daemon 的 PID。最后 Tauri 用同一份主机配置打开终端，执行一条合成命令并正常退出。

`-SftpTabs` 和 `-Splits` 需要交互式桌面和 Docker。测试以两个独立的回环 OpenSSH 夹具提供真实 SSH，只对 SFTP 子系统限速，以便在传输进行中切换标签或窗格，并检查目标路径、文件摘要和 SSH 登录次数。

W6 使用同一发布包、Docker OpenSSH 和独立的 SSH 交互认证服务。Python 依赖放在隔离虚拟环境，复验使用一次性密钥与合成凭据。

```powershell
python -m venv apps/windows/.build/management-venv
$python = (Resolve-Path apps/windows/.build/management-venv/Scripts/python.exe).Path
& $python -m pip install paramiko
./apps/windows/scripts/test-pty.ps1 -Package $package -Management -Container -ManagementPython $python
```

2026-12-17 在 Win11 x64 Build 26300 完成连续 20 轮 WinUI 生命周期回归，并单独通过 WinUI 到 Tauri 的切回用例。每轮旧 PTY 均已注销。Tauri 切回时使用同一共享 daemon，通过命令片段提交命令，远端回读通过，主机配置文件摘要一致。单屏 100% 下中文组合、候选导航、取消、失焦与四行输入通过。独立 Windows 机器、其他输入法及跨屏有待复验。

### 2026-12-17 验收记录

Windows 11 x64、Ghostty 1.1.0、CLI / daemon 0.6.0、WSL2 Ubuntu 26.04 OpenSSH 10.2p1。完整测试发现不一致时返回 **2**，其他意外失败返回 1。空体审批仅用于该独立夹具内的合成命令。

| 对照 | 实测 |
| --- | --- |
| T01 发现 | 并发发现复用同 PID，端口占用、配置不符、PID 不符均未误连。单独重启后旧实例验证失败，手动打开另一别名无旧输入 |
| T03 中文 | 原始 PTY 收到“中文”及回车的 `E4 B8 AD E6 96 87 0D`。WinUI 中用微信输入法执行 `echo 中文` 得到远端回显 |
| T04 / T05 | `stty size` 核对 29 行 91 列、31 行 103 列。vim、less、tmux 返回主屏。编号输出超过 2 MiB，尾标 310000，shell PID 和 PTY ID 保持。窗口切页期间继续接收，返回可输入，窗口退出后服务仍响应 |
| T06 阻塞 | 独立 exec、整行提交、逐键后单独回车的批准、拒绝和超时均验证。等待时后续输入排队。拒绝会丢弃所在的整个消息，多行消息亦然。单独回车被拒时之前已回显的文字仍在远端，排队字符接在末尾 |
| T06 文本 | 在 `2650b57` 上重新构建并运行完整矩阵，退出码为 0。普通提交、光标查询后提交、括号粘贴的审批与审计均为 `echo W3CHECK 中文`。远端程序收到 `ESC[2;1R`，vim 退出未触发额外审批 |

初测使用 `41badba`，完整矩阵返回 2。光标回复 `ESC[2;1R` 和粘贴标记 `ESC[200~`、`ESC[201~` 混入审批与审计，vim 退出 `:q!` 前累积 37 个回复字符并触发额外审批。`1516d74` 在 daemon 中按 PTY 跟踪查询和终端模式，保留 SSH 原始字节，审批时排除匹配的回复和粘贴标记。窗口和输入法结果来自初测，新基线复跑了无窗口的完整 PTY 矩阵。以上不覆盖 W4 控制台、物理键盘、所有故障注入或日常使用验收。

## W2 离线样例

保留整个发布目录，双击 `Agent2SSHNative.exe`。启动后显示 UTF-8、宽格、组合字符、样式和颜色样例。底栏显示焦点、主副屏、行列数、缩放比例和光标位置。悬停在版本上可查看实际加载的 DLL 路径。

| 操作 | 行为 |
| --- | --- |
| 单击终端并输入 | 本地回显文本。下方显示最近一笔输入的十六进制字节。输入记录保留最近 32 个事件，单笔最多展示前 128 字节，重置或退出后清空 |
| 中文候选 | 组合时显示本地预编辑，记录事件顺序和长度。最终选词才编码。Esc 取消，失焦丢弃尚未提交的组合 |
| Enter、Tab、Ctrl+C | 分别编码为 `0D`、`09`、`03`。回车和中断会在离线样例中另起提示行。方向键只展示编码 |
| 滚轮、滚动条、拖选 | 浏览合成历史，按住鼠标左键拖选。Ctrl+Shift+C 复制，Ctrl+Shift+V 粘贴。演示默认开启括号粘贴 |
| 鼠标上报 | 开启 SGR 左键上报，按住 Shift 临时改为拖选。主屏上方向键为 `1B 5B 41`，点击「副屏」后为 `1B 4F 41`。再次点击恢复主屏 |
| Ctrl+滚轮、字号按钮 | 按实际像素对齐网格。点击数字恢复 16。F6 在工具栏和终端间切换，F11 切换全屏 |

`Terminal/VtViewport.cs` 用 Ghostty 的渲染状态迭代脏行，在同一个锁内复制可见网格。帧保留未变化行的引用，Win2D 与上一次实际绘制的行比较，跳过中间帧也不会漏画。滚动、尺寸、字体、DPI 或设备变化时重建画面。离线演示由 UI 线程串行驱动，远端会话使用单独的 WebSocket 收发循环。

## W2 窗口复验

在已登录的桌面运行，脚本只对本轮启动的前台窗口发送模拟按键。期间保持测试窗口在前台。先按下文发布并保留 `$package`。

```powershell
./apps/windows/scripts/test-view.ps1 -Package $package
# 预先选择中文输入法，确认 zhongwen 的首候选为“中文”
./apps/windows/scripts/test-view.ps1 -Package $package -ChineseIme
```

- 基础检查覆盖焦点、Tab、Ctrl+C、方向键、主副屏、滚动、字号、连续缩放、最小化恢复和全屏。按 UI Automation 的屏幕坐标核对输入框与光标，允许 1 个物理像素的取整差。
- `-ChineseIme` 还检查候选方向键、退格、Esc、失焦、重新聚焦和连续四行。数字 1 与空格交替选词，每次只应收到一次 `E4 B8 AD E6 96 87`，回车另收一次 `0D`。若首候选不同，人工比对实际选词的字节。
- 人工复验分别使用微软拼音和微信输入法。先选输入法再开窗，再试聚焦后切换。观察候选框是否靠近光标，取消、切换焦点、关闭重开后是否残留拼音。分别在 100%、150%、200% 和跨屏时检查光标及宽字符对齐。拖选“你好”并复制粘贴，核对中间为 `E4 BD A0 E5 A5 BD`，两侧各有一个括号粘贴标记。窗口脚本不改系统输入法配置或剪贴板。

## W1 离线 VT 验证

在 Windows 11 x64 上使用 PowerShell 7.3+，需要 global.json 指定的 .NET SDK、.NET 10 目标包和 x64 运行时。在仓库根目录运行以下命令。首次准备官方 DLL 需要联网，已有完整缓存后可离线复验。此入口不依赖 WinUI、Rust、SSH 服务或系统剪贴板。

```powershell
./apps/windows/scripts/test-vt.ps1
```

脚本核验签名和压缩包，运行 Release 测试，输出实际 DLL 路径、版本和各组结果。测试失败时返回非零退出码。

- `Fixtures/vt.json` 存放合成输入和手写期望。输入只在分片前编码一次 UTF-8。每个样例分别整块写入、逐字节写入、在每个内部字节边界切成两块，再按种子 17、1049、20261217 各回放一次。14 组共 394 次，每次创建独立 VT。
- `rows` 从最早的历史行开始，前 `history` 行不计入可见高度。每项占一格，空串和省略的行尾表示空格位，`~` 表示前一个宽字符的续格。坐标从 0 开始，光标相对活动屏，样式相对完整网格。颜色使用 `index:N` 或 `#RRGGBB`，属性位按 1.1.0 的 `style.h`。另核对自动换行、光标待换行及可见性、主副屏、OSC 标题和完整回写字节。
- Ghostty 1.1.0 的默认模式下，👩‍💻 占两组宽格。收到 `CSI ? 2027 h` 后，同一序列占一组宽格。两个样例都保留，绘制时应服从 VT 的格宽。全历史快照用于小样例核对，后续实时绘制另用渲染状态和脏行。
- `Tests/Interactions.cs` 覆盖功能键和 Ctrl+C、鼠标左键、焦点、线性及矩形选择、尺寸变化、普通与括号粘贴、多行拒绝及查询顺序。再交替使用两个会话，执行 100 轮创建、释放、重复释放和释放后调用，期间强制 GC。所有回写来自 WRITE_PTY，借用的字节在回调返回前复制。
- 失败时先看样例名和分片方式。整块结果与期望不符时检查格坐标、期望值、实际值及文本或回复的首个不同字节。仅分片失败时自动逐前缀与整块对照，`input offset` 是首次可观察到差异的输入字节位置，可能晚于出错字节。偏移从 0 开始。

## 发布目录

`versions.json` 记录基线提交、工作区是否有改动、运行库及辅助程序版本、DLL 摘要。两个辅助程序放在 `tools/`，供 W3 发现和启动匹配的 daemon。许可与来源见 `licenses/`。

## 从源码发布

使用 PowerShell 7.3 或更高版本，从仓库根目录运行。需要 .NET SDK 11.0.101 或同一功能带更新补丁（见 global.json），.NET 10 目标包、Windows 11 SDK 26100、Rust stable MSVC、Visual Studio C++ 构建工具和 Git。首次还原需要访问 NuGet、GitHub、Ghostty 和 Cargo 依赖源。构建脚本在 Windows 工程目录内选择 SDK，目标为 net10.0-windows10.0.26100.0 / win-x64。

```powershell
$package = Join-Path $PWD "apps/windows/artifacts/Agent2SSH W9 分屏 $(Get-Date -Format yyyyMMdd-HHmmss)"
./apps/windows/scripts/build.ps1 -OutputDirectory $package
./apps/windows/scripts/smoke.ps1 -Package $package
```

- 发布到新目录，不覆盖旧版本。省略 `-OutputDirectory` 时使用带时间戳的默认目录。运行包包含 .NET 与 Windows App SDK。系统级组件仍需在独立机器上复验。
- `prepare-ghostty.ps1` 在忽略的 `.build/` 下载并校验 Minisign，使用 [Ghostty 官方公钥](https://lib.ghostty.org/vt/installing.html) 验证发布清单签名，再按固定 SHA-256 校验 x64 压缩包。使用该包的 DLL、头文件和许可证。首次构建应用前可以单独运行此脚本。
- `build.ps1` 按锁文件还原 NuGet 和 Cargo 依赖。Rust 构建输出隔离在 `.build/rust/`，不从 Tauri 的目标目录复用二进制。发布时显式包含应用 PRI 和两个 XBF 资源，缺失这些资源会导致窗口启动失败。
- 冒烟测试需要已登录的交互式桌面。脚本在独立的中英文混合路径复制整个包，清除子进程的 .NET 和 NuGet 环境覆盖，PATH 仅保留 Windows 系统目录。分别核对两个辅助程序的版本。通过 UI Automation 启动、重建 VT、关闭、重开，确认四个关键模块均从该包加载。最后在临时副本内移走 DLL，验证缺失提示和正常退出。测试结束回收临时副本。界面文字和字体仍需目视复核。
