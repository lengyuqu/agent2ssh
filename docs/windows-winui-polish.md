# Agent2SSH Windows 原生端精修开发提示词

## 任务与交付边界

你负责在 Agent2SSH 的 apps/windows 内完成四阶段 WinUI 3 精修和 Windows 11 实机验收。起点为 37aa10b6，执行前复查 Git 及工作区。保留现有功能和用户修改，保留 Mica Alt、七种界面主题、十一种终端配色、设置中心四组十九页和布局偏好。保持中英文、长主机别名、文件路径和终端等宽文字可读。默认不提交、不发布、不更新日用安装。

每个阶段先检查当前实现，再修改、构建、运行隔离的真实 WinUI 并记录问题。保留 AutomationId、键盘顺序、快捷键、帮助文本、原始输入、选区、风险判断和确认流程。不得为了测试跳过登录、模拟操作成功、修改业务协议、改变焦点默认动作或重新发送结果未知的操作。不要重排 VT 渲染层，不将界面主题写入主机或同步配置。WinUI 原生模板已有的行为尽量复用。

## WUI-01 基础控件和主题

- 在 App.xaml、Styles 与 UiTheme 中建立共用的尺寸、字体、间距、交互颜色和焦点规则。高密度工作区与设置表单允许不同的留白。
- 让 XAML 和 C# 创建的普通、强调、次要、危险、图标操作使用同一组模板，清除重复定义。覆盖输入框、密码、组合框、数字、勾选、单选、开关、滑块、滚动条、提示、列表、展开面板和菜单。
- 核对常态、悬停、按下、选中、禁用、聚焦和错误提示，检查每套主题的对比度。避免按钮截字、焦点被裁和小图标错位。保留原生输入法、密码显示、清除按钮及辅助功能。

## WUI-02 工作台与常用路径

- 优化导航、标题菜单、标签、启动空状态和主机目录。目标、当前连接及普通信息分层，折叠或缩窄后保留能到达相同功能的入口。状态同时提供文字。
- 优化活动、审计、审批、传输、命令面板及凭据页。修复滚动区错位，处理长文本、无数据、读取中及错误反馈。优化终端文件工具栏、列表、预览和状态。不得遮挡终端、打断 SSH、重建输入或引起额外网络操作。
- 用真实 OpenSSH 验证终端、多分屏、远端文件浏览、查找和换色。检查常用布局和首次启动。

## WUI-03 窗口与对话框

- 逐类核对现有 26 个窗口以及 ContentDialog 和浮层。主窗口、设置、执行、Playbook、录制、独立文件及编辑、策略、环境、片段、拓扑、服务监控、批量任务、登记服务工具都要覆盖。
- 在创建处显式标注主要、次要、危险操作。不得依赖按钮中文名称猜测用途。表单标题、字段、信息条、列表与底部操作应有稳定对齐和层级。窄窗口应重排或滚动。
- 审阅创建主机、删除确认、执行检查、编辑和退出弹窗。使用合适的窗口根和焦点，取消按钮不得与主操作争夺视觉重点。保持 Esc、Enter、Tab 和关闭时保护草稿的行为。

## WUI-04 微交互、适配与验收

- 仅添加短时、可随系统关闭的交互反馈。避免持续动画、后台刷新闪动和全树重建。验证普通、紧凑、专注模式，深浅及命名主题，实际可用的 100%、125%、150%、200% 缩放，系统高对比度和关闭动画。分清真实 DPI 与调整窗口大小。
- 运行 Release 构建、VtTests、settings-navigation-tests、PowerShell 语法检查和包冒烟。用独立配置、布局、临时端口及测试主机，保留日用进程和用户数据。每阶段保存同场景截图，逐项报告实测、静态覆盖、未测和失败原因。对可复现缺陷继续修复并回测。不得用模型测试替代 UI 或 SSH 验收。
- 最终提供关键文件、前后图、测试回执、可重跑的命令和遗留问题。保持变更可审查。

## 复跑步骤

在 Windows 11 交互桌面使用 PowerShell 7.3 或更高版本，从仓库根目录执行。截图来自单独启动的测试进程。请分开运行各个桌面用例，以免前台切换干扰菜单和快捷键。

~~~powershell
$root = Join-Path $PWD ("apps/windows/artifacts/wui-" + (Get-Date -Format yyyyMMdd-HHmmss))
$pkg = Join-Path $root app
$oldConfig = $env:AGENT2SSH_CONFIG_DIR
$env:AGENT2SSH_CONFIG_DIR = Join-Path $root isolated
New-Item -ItemType Directory -Path $env:AGENT2SSH_CONFIG_DIR | Out-Null
try {
    ./apps/windows/scripts/build.ps1 -OutputDirectory $pkg
    dotnet run --project apps/windows/Tests/VtTests.csproj -c Release
    dotnet run --project apps/windows/scripts/settings-navigation-tests/SettingsNavigationTests.csproj -c Release
    ./apps/windows/scripts/smoke.ps1 -Package $pkg
    $probe = './apps/windows/scripts/review-winui-polish.ps1'
    pwsh -STA -File $probe -Package $pkg -OutputDirectory "$root/dark" -Extended -Tools -SettingsPages -Matrix -Keyboard
    pwsh -STA -File $probe -Package $pkg -OutputDirectory "$root/light" -Extended -Theme light
    pwsh -STA -File $probe -Package $pkg -OutputDirectory "$root/narrow" -Empty -Extended -Theme light -Width 760 -Height 550
} finally {
    $env:AGENT2SSH_CONFIG_DIR = $oldConfig
}
~~~

主窗口测试使用模拟主机清单，工具窗口测试会启动第二个隔离 daemon，写入测试片段并浏览临时样例文件。仅验证导航和控件，不运行该片段。真实 SSH、远端文件批处理及录制回放另行验收。

## 2026-12-29 实施和验收记录

基线为本地 main 的 37aa10b6。候选版本为 0.7.0+37aa10b6…dirty，Windows x64，.NET 10.0.16、Windows App SDK 2.7.2、Ghostty VT 1.1.0。客户端 DLL 的 SHA-256 为 AE92441B6235439E8DC7F5EEB910D75F62B4E1255255EB4B1FB107590D1BD202。此记录只适用于本次工作区构建。

| 阶段 | 主要修改 | 验证结果 |
|---|---|---|
| WUI-01 | 共享表单尺寸、圆角、字号、内边距、焦点及交互色。设置页按钮和输入框改为复用基础模板。 | Release 构建通过，常态、悬停、按下的强调按钮及说明文字对比度模型通过。 |
| WUI-02 | 统一标题栏和侧栏，主机状态图标配文字，启动卡片、文件列表、命令面板、凭据与审阅区域分层。 | 对照截图发现凭据页初次修改后仍偏移。将最大宽度移到滚动容器后，常规和窄窗口的清空按钮均在窗口内。 |
| WUI-03 | 窗口按功能显式设置按钮角色。操作行按可用宽度换行，明确文件元数据列。所有对话框展示入口使用相同的主题处理。 | 本地工具、12 个登记服务窗口及监控均已打开。浅色界面下的新增主机原本看不到高级选项，修正弹窗主题后验证了显示、展开和收起。 |
| WUI-04 | 输入与列表使用 90 ms 短过渡，跟随系统动画偏好。高对比度取系统颜色，禁用材质。 | 实机切换 7 种界面主题、11 种终端配色和 3 种工作区布局。逐项核对 19 页设置标题。验证新增主机 Tab、Esc，以及设置 Ctrl+逗号、Ctrl+F、Enter、Esc。 |

- 桌面覆盖包括主窗口、设置、执行、本机环境、独立文件和文本编辑、Playbook、拓扑、批量隧道、策略、命令片段、监控、12 类登记服务工具、远程文件批处理和回放，共 26 类窗口。打开窗口不能证明全部操作成功。40 处 ContentDialog 创建点共用主题入口，未逐个执行破坏性确认。
- 真实链路另外使用一次性 Docker OpenSSH 及临时密钥。两个空闲 SSH 窗格在设置仍打开时均从浅色 #F8F9FA 切到 Dracula #282A36。通过 SFTP 打开样例 JSON，换色后查找仍为第 1 项共 1 项，字符串、键名和布尔值颜色可区分。远端批处理窗口只检查预填和可用状态。回放使用合成 asciicast v2，在实际 Win2D 画面上取样确认文字和换色。
- VtTests 包含 14 组样例、394 次回放，设置导航 172 项断言通过。完整构建有既有 Rust home_dir 未使用警告。一次并行冒烟未能打开离线菜单，单独重跑通过两次启动、VT 重建、缺失 DLL 诊断及正常退出。未复现稳定的产品缺陷。
- 显示器实测为 96 DPI。760 × 550 是窄窗尺寸，不能替代 125%、150%、200% 实机缩放。系统高对比度仅有配色模型验证，未切换系统高对比度或关闭系统动画。未做全量历史回归、屏幕阅读器和物理输入法验收。没有修改日用安装、发布或推送。
