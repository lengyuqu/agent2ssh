# Agent2SSH Windows · 第三轮 WinUI 精修开发提示词

## 开发任务

你在 Windows 11 上负责从基线 `923ec278` 完成 WUI-11 至 WUI-16，逐项修复 19 条复查记录，给出代码、实机前后对照、复跑命令及未覆盖项。保持 WinUI 3、应用主题、终端配色、Mica、窗口组织和已有快捷键。先检查分支、本地修改与实际安装版本。只改 Windows 产品、验收代码和对应文档，保留用户数据和原日用版，不提交、不推送、不发布。

## 实施顺序与验收条件

1. WUI-11，R1–R3。已处理审批也可按主机或命令筛选。验证仅历史、待处理和空数据，拒绝操作只能影响筛选可见待审批。200、210、250 DIP 侧栏选中长别名后，在 1050×400、430、490 仍能切换主机，详情完整可查。把单机和批量主动作固定到命令旁，按模式显示。720×480 和 820×576 下全选五台主机后按钮完整、参数可达，Ping 保留草稿。
2. WUI-12，L1、L4、U1、U3、U6。修复首次打开纯文本时应用与终端混合配色。验证深色应用配浅色终端、跟随系统配 Dracula、浅色及语法高亮，核对真实文字像素、查找和重开。小高度切换文件与终端，保证最少一行完整条目，不关闭会话。独立文件缩放保持选中行和路径草稿，短日期与完整提示共用。预览入口不重复，键盘和被借用 SSH 连接不受影响。
3. WUI-13，L2、L5、U7。登记隧道直接入口支持选择、刷新和空状态，使用经核验的服务快照。多服务不代选，已有拓扑绑定保持原范围。可切换服务时清理旧目标，拒绝过期读取，未选规则不允许执行操作。555×420 时连接列表、详情和主动作均可达。管理入口按语义分组，监控状态和指标分层展示。
4. WUI-14，R4、R5、L3、U2、U5。搜索有文本时在框内与失焦后都提供一个清除入口，保留 Esc、中文输入及回焦。审计空态只提示一次。两条待审批和提醒条共存时，720×400 仍能核对内容，策略与维护可达。在线诊断以刷新和日志为主，离线保留启动。片段区区分空库、未选择、筛选无匹配、已选本机与登记服务操作。
5. WUI-15，L6、U4。510×460 拓扑筛选不截断，长别名可区分。820×520 展开详细信息后 Playbook 目标和运行入口仍可见。非法 YAML 给出中文定位和可复制原始错误，未应用草稿不得保存或运行。
6. WUI-16，T1。迁移依赖空态隐藏控件的脚本，不能删断言掩盖问题。回归前五阶段、原窗口尺寸、19 页设置、主题配色、键盘、终端回放、包启动、随包 ConPTY、本机 CMD、双服务和测试 SSH 文件流程。记录实际 DPI，未实测的平台和环境单列。

## 约束

控件优先复用原实例、标识与事件。不可靠增大最小窗口、删除功能、静默丢弃输入或截掉目标来通过检查。切换布局不能触发执行、写入或重试。保持来源、服务实例、主机、文件方向与任务回执绑定。真实窗口用独立配置、临时端口和测试数据，串行驱动，禁止操作个人服务或真实审批。按实际可见范围、内容、选中项和焦点验收，区分模型、真实交互和未覆盖场景。仅在用户另行要求时更新安装和推送。

## 实施回执

2026-12-30，Windows 11 x64，96 DPI。以已安装的 `923ec278` 为对照，测试包为 0.7.0 本地工作树构建。本次未改动共享 Rust 协议、真实配置、日用安装或版本号。

| 阶段 | 记录 | 实测结果 |
| --- | --- | --- |
| WUI-11 | R1 | 仅有两条历史记录时，筛选 west 后显示 1/2。空审批和两条合成待审批分别检查，筛选无匹配时没有批量拒绝动作。 |
| WUI-11 | R2 | 200 DIP 侧栏选中长别名，主窗口 1050×490、430、400 时，列表可见高度分别为 174、114、84 DIP。低高度使用单行摘要与图标，鼠标悬停可查看完整目标。 |
| WUI-11 | R3 | 820×576 和 720×480 全选后，运行批量及后台执行各高 32 DIP。最小窗口目标列表从 23 升至 75 DIP。执行本机 echo 后展开高级选项，仍可读回结果标记。切换 Ping 后草稿保留。 |
| WUI-12 | L1 | 深色应用搭配浅色终端，首次预览纯文本的正文像素对比度约从 1.05∶1 升至 15.52∶1。重开一致。修复涉及文本框可见性、默认前景色及主题应用后的延迟重绘。 |
| WUI-12 | L4、U6 | 真实本机 CMD，720×400 下单独呈现文件面板，列表高 72 DIP。使用返回按钮回到终端。工具条预览可用时，更多菜单不重复显示同一入口。 |
| WUI-12 | U1、U3 | 独立和登记服务文件复用可随宽度缩短的时间显示。缩小到 680×465 后，选中的 readme.md 高 26 DIP，完整位于视口中。单栏切换时以路径两端标识目标，复制方向提示仍使用完整路径。 |
| WUI-13 | L2 | 零、一、多登记服务分别验证。多服务手动切换别名并清空登记后不保留旧规则。两台测试 daemon 和真实 SSH 下通过工作台直接选服务、选规则、刷新后保持规则、拓扑精确定位、返回、路由与权限变化检查。 |
| WUI-13 | L5、U7 | 555×420 同屏显示主机行、详情和主要操作。管理窗口原 19 个动作按用途分组，监控把四项计数单独列出，保留耗时与复用信息。 |
| WUI-14 | R4、R5 | 搜索失焦后仅保留原生清除入口。初测回焦断言失败，增加显式回焦后通过。审计空查询用单条说明，筛选无匹配单独提示。 |
| WUI-14 | L3 | 720×400 且有提醒条及两条待审批时，卡片滚动区从 7 升至 164 DIP。第一条请求的内容和审批动作完整可见。全部放行的警示保持在滚动区外。 |
| WUI-14 | U2、U5 | 760×520 下日志高 85 DIP，展开后为 305 DIP。在线显示日志切换，离线保留启动。片段列表分空库、无匹配、待选择、已选择状态。 |
| WUI-15 | L6、U4 | 510×460 拓扑重置按钮为 44×32 DIP，初始缩放下限 75%，支持平移及手动适应全图。820×520 展开 Playbook 详情并输入非法 YAML 后，主机选择和运行按钮各高 32 DIP，保存禁用，保留原始错误详情。 |
| WUI-16 | T1 | 新增历史与待审批、选择后缩窗、批量控件、首次预览、返回终端、失焦清除、日志展开、拓扑和隧道回归。修订旧 PW08 和共享核心脚本的界面定位。 |

### 复跑方式

从仓库根目录打开独立 PowerShell 7.3 以上会话。使用可交互桌面，界面用例串行运行。真实 SSH 测试需要 Docker、测试用 OpenSSH 镜像与对应工具。本机通过临时命令行适配器调用 WSL 内的 Docker，未将适配器打入产品包。

```powershell
Set-Location apps/windows
$out = [IO.Directory]::CreateTempSubdirectory('a2s-wui3-').FullName
$pkg = Join-Path $out app
$env:AGENT2SSH_CONFIG_DIR = [IO.Directory]::CreateDirectory("$out/model").FullName
& ./scripts/build.ps1 -OutputDirectory $pkg
dotnet run --project Tests/VtTests.csproj -c Release
dotnet run --project scripts/settings-navigation-tests -c Release
pwsh -NoProfile -STA -File scripts/smoke.ps1 -Package $pkg
pwsh -NoProfile -STA -File scripts/review-winui-polish.ps1 -Package $pkg -OutputDirectory "$out/ui" -Geometry -Keyboard -Matrix
foreach ($state in 'Pending','Empty','History') {
    pwsh -NoProfile -STA -File scripts/review-winui-polish.ps1 -Package $pkg -OutputDirectory "$out/$state" -ReviewOnly -ReviewState $state
}
pwsh -NoProfile -STA -File scripts/review-winui-polish.ps1 -Package $pkg -OutputDirectory "$out/light-terminal" -PreviewCheck -Theme dark -PreviewPalette light
pwsh -NoProfile -STA -File scripts/review-winui-polish.ps1 -Package $pkg -OutputDirectory "$out/dracula" -PreviewCheck -Theme system -PreviewPalette dracula
pwsh -NoProfile -STA -File scripts/review-b16-files.ps1 -Package $pkg -OutputDirectory "$out/files" -B19Operations
pwsh -NoProfile -STA -File scripts/review-b19-topology.ps1 -Package $pkg -OutputDirectory "$out/topology"
pwsh -NoProfile -STA -File scripts/test-pty.ps1 -Package $pkg -Container -LocalPeer
pwsh -NoProfile -STA -File scripts/review-shared-core.ps1 -Package $pkg -OutputDirectory "$out/core" -Ui
```

### 验收结论和范围

- Release 目录由本地工作树构建，清单标为 `923ec278…dirty`。复核 554 个文件。末次调整仅涉及设置搜索回焦，重建前后产物差异只有 `Agent2SSHNative.dll`。
- 最终包的主界面矩阵记录 96 条 PASS 和 79 张截图。切换并核对 19 页设置、7 种应用主题、11 种终端配色、3 种布局。另用 760×550 浅色空白配置检查首次使用与 19 个设置页。独立目录两次启动、重建 VT 和缺库提示均通过。
- 预览像素用例对首行内区采样，排除边框并剔除两端各 20 个极值。深色配浅色终端、浅色配浅色终端约 15.52∶1，跟随系统配 Dracula 约 13.36∶1。首次和重开均通过。此处数值反映这三组样例，不能外推为全部主题或所有语法标记的对比度。
- 双服务登记拓扑测试 8 组通过，包含直接入口和拓扑入口。真实 CMD 及 OpenSSH 联动 7 项通过，覆盖混合广播、借用与独立连接双向 SHA-256、取消、原会话存活和远端断连。共享核心实机脚本及其界面检查通过，核对真实任务输出、会话占用、隧道和片段选择。此次首次尝试使用没有 SSH 监听的样例配置建立规则，服务正确拒绝连接，随后切换到真实 OpenSSH 测试容器完成规则验证。
- 在最后一次回焦修正前，登记服务文件专项 6 组通过，非空队列在 780×570 高 52 DIP。终端模型 14 组、394 次回放和 172 项设置导航断言通过。141 个 PowerShell 脚本通过语法检查。
- 未切换系统 DPI、系统高对比度或输入法候选窗，未跑全部历史 P1 套件。PW08 的空态、待审批和仅历史路径由隔离实机专项覆盖。未向真实业务主机发命令，未作审批决定。Rust 构建仍提示既有的 `home_dir` 未使用警告。
