# Agent2SSH Native for Windows · W3

Win11 x64 原生终端 PoC。WinUI 3 提供窗口和输入法宿主，Ghostty VT 1.1.0 维护屏幕和输入模式，Win2D 绘制网格。启动仍进入离线样例，默认不读个人配置。点击「主机」会查询本地 daemon，必要时启动包内匹配版本。打开远端终端后，**输入会真实发送给 SSH 主机**。

**W3 仅供隔离测试。** 使用包含 `1516d74` 修复的 daemon 时，审批一致性复验通过。旧进程也可能报告版本 0.6.0，复用时请核对其构建来源。尚未接入 W4 审批控制台，审批需要由独立客户端处理。

## W3 远端终端

1. 保留整个发布目录及 `tools/`。在现有 Agent2SSH 中准备已能通过密钥认证的主机。首次验证建议直接用下方隔离测试。
2. 点击「主机」，按别名、地址、用户或标签搜索。单击选择，双击或点击「打开终端」才申请 PTY。执行暂停时不能新建。标为保留连接的条目不代表当前 PTY。
3. 「活动」显示本窗口的会话状态、终端 ID 和接收量。切页继续解析字节，隐藏的终端不接收按键。「终端」返回同一会话。远端模式没有本地回显和按键日志，可用 Shift 拖选或点击「本地选区」临时覆盖远端鼠标模式。
4. 主动替换、断开或关闭活动终端时有确认。断开后保留画面，可手动重开或返回离线样例。退出程序保留共享 daemon。输入报错时先核对远端命令行，分次键入的文字可能还留在远端。

`Daemon/DaemonClient.cs` 调用同目录包的 CLI，检查状态、锁和监听情况，核对健康响应的版本、PID 和配置目录。发现等待最多 30 秒。默认回环地址为 `127.0.0.1:7722`，沿用 `AGENT2SSH_CONFIG_DIR` 和 `AGENT2SSH_DAEMON_ADDR`。HTTP 与 WS 使用 Bearer 头。只读查询遇到 401 允许重新发现，终端和输入不自动重放。

`Daemon/PtySession.cs` 对每个 PTY 新建 WebSocket 和有界发送队列。二进制分片直接顺序送入 VT，控制消息收齐后解析。connected 后同步实际行列，尺寸单独合并。按键、已提交文本、粘贴、协议回复分别保持消息边界。收到 shutdown 后停发、继续排空输出。接收循环先完成 VT 处理，再读取下一批。UI 只合并绘制，关闭后废弃旧队列。

## W3 隔离复验

从仓库根按下文构建 `$package`。需要 PowerShell 7.3+、WSL2 Ubuntu、非 root 用户、可访问 Windows 临时目录及回环转发。Linux 端需有 OpenSSH server、ssh-keygen、Bash、Python 3、vim、tmux 和 less。测试脚本使用单独配置、两个别名、一次性密钥及高位端口，不停用现有服务。Linux 夹具优先读取 `/usr/sbin/sshd`，也支持在 Ubuntu 26.04 x64 把同发行版的 openssh-server 和 libwrap0 用 `dpkg-deb -x` 解到 `~/.cache/agent2ssh-w3/`。不需要启动系统 sshd 服务。

```powershell
# 使用真实 WinUI 窗口，运行时保持窗口位于前台
./apps/windows/scripts/test-pty.ps1 -Package $package -Window
# 只验证传输、终端和重启，不作为审批验收
./apps/windows/scripts/test-pty.ps1 -Package $package -ViewOnly
# 完整矩阵，包括独立 HTTP 审批客户端
./apps/windows/scripts/test-pty.ps1 -Package $package
```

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
$package = Join-Path $PWD "apps/windows/artifacts/Agent2SSH W3 终端 $(Get-Date -Format yyyyMMdd-HHmmss)"
./apps/windows/scripts/build.ps1 -OutputDirectory $package
./apps/windows/scripts/smoke.ps1 -Package $package
```

- 发布到新目录，不覆盖旧版本。省略 `-OutputDirectory` 时使用带时间戳的默认目录。运行包包含 .NET 与 Windows App SDK。系统级组件仍需在独立机器上复验。
- `prepare-ghostty.ps1` 在忽略的 `.build/` 下载并校验 Minisign，使用 [Ghostty 官方公钥](https://lib.ghostty.org/vt/installing.html) 验证发布清单签名，再按固定 SHA-256 校验 x64 压缩包。使用该包的 DLL、头文件和许可证。首次构建应用前可以单独运行此脚本。
- `build.ps1` 按锁文件还原 NuGet 和 Cargo 依赖。Rust 构建输出隔离在 `.build/rust/`，不从 Tauri 的目标目录复用二进制。发布时显式包含应用 PRI 和两个 XBF 资源，缺失这些资源会导致窗口启动失败。
- 冒烟测试需要已登录的交互式桌面。脚本在独立的中英文混合路径复制整个包，清除子进程的 .NET 和 NuGet 环境覆盖，PATH 仅保留 Windows 系统目录。分别核对两个辅助程序的版本。通过 UI Automation 启动、重建 VT、关闭、重开，确认四个关键模块均从该包加载。最后在临时副本内移走 DLL，验证缺失提示和正常退出。测试结束回收临时副本。界面文字和字体仍需目视复核。
