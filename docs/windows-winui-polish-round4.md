# 第四轮 WinUI 精修开发提示词

## 任务和基线

负责 Agent2SSH Windows 11 x64 原生客户端第四轮精修。以日用版 `6203432c` 为实机对照，在已快进的 `5087ee80` 上实现并验收 WUI-17 至 WUI-22。保留共享工具和 daemon 0.7.0 的上传恢复改动。先检查工作区及本机状态，按阶段修改、编译、对照、回归并记录结果，处理下列全部 19 条记录。保持现有 WinUI 3、Mica、主题、快捷键、可访问名称与业务路由。

## 分阶段实现和验收

1. WUI-17（R1、R2、L1）。文件时间按实际排版列宽显示月日、月日时分或完整年月日时分。覆盖初始宽窗、缩小、放大、重读和模板复用，用实际渲染核对精度，保留完整提示。区分拓扑初次展示、主动适应和手动缩放，筛选后重新布局可见节点，详情展开后保持选中目标可见。登记 MCP 窗口在 510×410 和 680×500 有五台主机、空查询和仅工具查询时，工具行、打开按钮和目标都能核对。
2. WUI-18（R3、R4）。在 200、210、250 DIP 主机栏选中长别名时连续缩放，避免 512→514 列表突然缩水。终端和文件共用空间时按实际可用高度与终端行高判断，避免仅剩一行。保留显式文件视图选择、终端进程、输入和焦点。
3. WUI-19（L4、L5、L6）。在 720×480 全选并预览批量目标后，清单和主动作同步可见。文件区重新打开、变窄、换栏或恢复时让所选项可见，显示选择数量与主选项。单栏模式优先呈现左右路径不同的部分，保留完整提示、方向和二次核对。
4. WUI-20（R5、R6、L3、U1、U3）。12 条双行待审批并筛选 4 条后，720×400 可同时核对请求和单项动作。保留策略入口、姿态及全部放行警示。审批策略缩小来源摘要和空白索引，保留确认细节。登记管理保留四个分类与 19 个入口，支持小窗快速跳组。隧道固定底部动作并明确区分刷新登记与刷新当前规则。
5. WUI-21（L2、U2、U4、U5、U6）。YAML 诊断跟随文本版本，撤销到基线或返回表单时移除过期提示，不覆盖结果未知警告。优化环境空库、新建表单、会话及任务空态和片段参数执行，按需要展示预览、执行结果及校验。关于与诊断展示可复制的客户端版本、短提交、构建状态和独立 daemon 版本。
6. WUI-22（T1）。增加状态转换回归，覆盖时间内容、拓扑节点、侧栏相邻尺寸、文件切换、审批筛选和登记工具窗口。执行原生 Release 构建、包冒烟、随包 ConPTY、终端模型、设置导航、主题配色、实机小窗、双服务及测试 SSH。区分实测、模型和未验证环境。保留可复现步骤、对照截图及测试回执。

## 实施边界

不靠提高窗口最小尺寸、移除功能、削弱断言或隐藏错误通过验收。调整布局不得写入用户草稿、重发命令、切换真实目标、自动批准或重试未知结果。所有实机验证用隔离配置、测试主机、合成数据及临时端口，窗口串行驱动。不得污染个人目录和日用服务。无额外授权时不提交、推送、替换日用版或发布。

## 实施与复测回执

2026-12-30 在 Windows 11 x64、96 DPI 下复核。Windows 基线与上轮已安装的客户端相同。阶段构建用已验证的随包工具做界面对照，最终 Release 工作树包重新生成全部 Rust 工具，清单标记为 `0.7.0+5087ee80…dirty`。CLI、daemon 和 MCP 均为 0.7.0。没有安装到日用目录。

| 阶段 | 记录 | 结果 |
| --- | --- | --- |
| WUI-17 | R1 | 按 SizeChanged 事件的新宽度渲染。首次打开、缩窄再放大、重新读取三个场景，时间文本实际绘制宽度均为 93 DIP，包含年份和时分。保留窄列短日期和辅助功能全名。 |
| WUI-17 | R2 | 根据可见节点重排，主动适应模式在大小改变后保留。510×460 到 516×462 的缩放从 31% 调至 32%。选中后按别名筛选，单一目标在最终包中有 182×61 DIP 的可见矩形。 |
| WUI-17 | L1 | 登记 MCP 在主机和工具并存时压缩来源、搜索、主机区。空查询下 510×410 有 84 DIP 工具列表，680×500 有 134 DIP。打开按钮高 32 DIP。另测仅工具查询。 |
| WUI-18 | R3、R4 | 200 DIP 侧栏选中长别名时，1050×512 到 1050×514 的列表高度从 175 变为 177 DIP。终端分屏为字体与标题留出空间，文件独占模式退出多留 30 DIP 缓冲。720×520、500、490、400 连续缩小都没有提前恢复单行终端。 |
| WUI-19 | L4–L6 | 目标清单、目标数和运行按钮在参数滚动区外。最小窗口清单入口高 28 DIP，批量主动作高 32 DIP。终端文件在重新打开后核对 readme.md 仍被选中、完整可见。左右相似路径使用实际文字宽度和首个差异定位，保留全路径提示及复制方向。 |
| WUI-20 | R5、L3、U3 | 标题区显示审批姿态，并可跳转策略。12 条合成双行命令筛选出 4 条后，首条批准和拒绝按钮各高 32 DIP，审批卡片区高 178 DIP。审批策略在窄窗收紧索引、来源和表单，保留完整详情。 |
| WUI-20 | R6、U1 | 登记管理四组在 720×500 下能同屏看到全部 19 个入口，提供分组跳转。隧道按用途区分刷新登记和刷新规则，底部操作独立于列表滚动。 |
| WUI-21 | L2、U2 | 非法 YAML 仍阻止保存，恢复原文后清除过期诊断，保留未知执行警示。空环境库新建时使用全宽表单，路径按需展开。 |
| WUI-21 | U4–U6 | 会话和任务无数据时不展示重复空框，片段仅在有预览、结果时显示对应区域。关于与诊断可选择复制短提交、构建状态和 daemon 版本。 |
| WUI-22 | T1 | 将真实像素、选中目标、尺寸转换、长命令审批、登记服务工具和文件重新打开写入回归脚本，另更新参数片段用例的跨窗定位。 |

### 复跑

在仓库根目录另开 PowerShell 7.3 以上会话，保证交互桌面可用并串行运行实机脚本。使用独立测试根目录和可用的 Docker OpenSSH 测试镜像。本机使用临时命令行适配器连接 WSL 内 Docker，适配器未打包。

```powershell
Set-Location apps/windows
$out = [IO.Directory]::CreateTempSubdirectory('a2s-wui4-').FullName
$pkg = Join-Path $out app
$env:AGENT2SSH_CONFIG_DIR = [IO.Directory]::CreateDirectory("$out/model").FullName
& ./scripts/build.ps1 -OutputDirectory $pkg
dotnet run --project Tests/VtTests.csproj -c Release
dotnet run --project scripts/settings-navigation-tests -c Release
pwsh -NoProfile -STA -File scripts/smoke.ps1 -Package $pkg
pwsh -NoProfile -STA -File scripts/review-winui-polish.ps1 -Package $pkg -OutputDirectory "$out/ui" -Geometry -Keyboard -Matrix
pwsh -NoProfile -STA -File scripts/review-winui-polish.ps1 -Package $pkg -OutputDirectory "$out/pending" -ReviewOnly -ReviewState Pending
pwsh -NoProfile -STA -File scripts/review-winui-polish.ps1 -Package $pkg -OutputDirectory "$out/files" -PreviewCheck -Theme dark -PreviewPalette light
pwsh -NoProfile -STA -File scripts/review-b19-topology.ps1 -Package $pkg -OutputDirectory "$out/topology"
pwsh -NoProfile -STA -File scripts/test-pty.ps1 -Container -LocalPeer -Package $pkg
pwsh -NoProfile -STA -File scripts/review-b16-files.ps1 -Package $pkg -OutputDirectory "$out/registered" -B19Operations -FixtureOnly
pwsh -NoProfile -STA -File scripts/review-shared-core.ps1 -Package $pkg -OutputDirectory "$out/core" -Ui
pwsh -NoProfile -STA -File scripts/review-b7-snippets.ps1 -Package $pkg -OutputDirectory "$out/snippets"
```

### 验收范围

- 最终包的主矩阵记录 118 条 PASS、90 张窗口截图。核对 19 个设置页、7 种应用主题、11 种终端配色及 3 种布局。另测长审批、文件重新打开与首次预览，深色应用配浅色终端时首次和再次预览的实测对比度均为 15.52∶1。210、250 DIP 侧栏在 512→514 时分别为 175→177、190→192 DIP。
- 完整包构建和独立目录冒烟通过，实际加载随包 ConPTY 1.25.261218001。测试包共 554 个文件，复核 SHA-256。VT 回放共 14 组 394 次，导航断言 172 项。PowerShell 脚本已做语法解析。
- 隔离双服务、Docker OpenSSH 实测通过 8 组拓扑及登记隧道导航、7 项本机和 SSH 联动、11 组片段执行及共享核心验证。登记文件专项使用 `-FixtureOnly`，验证双向字节、续传、取消与回执丢失后的只读核对。真实 WinUI 上传、下载和取消另由本机终端借用及独立 SSH 用例覆盖。
- 初次运行新增回归时因测试辅助函数重复导致错误。移除旧定义并重跑后通过。服务选择期间 UIA 可能因控件重绘抛出异常，验证以实际选中的目标为准，不重复提交。
- 本轮没有切换其他系统 DPI、系统高对比度、输入法候选窗或运行安装器生命周期。没有用个人连接和真实审批做测试。构建保留既有 Rust `home_dir` 未使用警告。
