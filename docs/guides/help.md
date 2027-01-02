# Agent2SSH 帮助总览

Agent2SSH 是本机使用的 SSH 能力层，覆盖桌面操作、CLI 自动化、daemon 持久会话、端口隧道、SFTP 文件传输和 MCP Agent 集成。本页用于快速定位入口、常用命令和安全模型。

## 首次使用

1. 在原生客户端的主机栏添加主机，或导入 `~/.ssh/config`：

   ```bash
   agent2ssh host import-config
   ```

2. 用低风险命令验证主机可用：

   ```bash
   agent2ssh exec mybox "hostname && uptime"
   ```

3. 需要本机执行（`agent2ssh local exec`）、常驻 shell 会话（`agent2ssh resident`）、持久 PTY 会话、端口转发、SFTP、Web 控制台或 MCP 前，先启动本地 daemon：

   ```bash
   agent2ssh daemon start
   ```

4. 查看本机状态：

   ```bash
   agent2ssh status
   ```

## macOS 原生应用

安装匹配的本地 daemon 后，可直接在主机栏新增第一台 SSH 主机。主机表单可引用已有私钥文件或选用受管密钥。通过「设置 → SSH 密钥」生成或复制私钥。可直接保存密码和持久私钥口令，凭据会自动加密。同一主机的凭据可以分别保留、替换或清除。「凭据」页可为选中的主机记忆临时私钥口令，供共用 daemon 的新连接使用。先断开保持连接再修改连接参数。导入 OpenSSH 配置会跳过已有别名。若远端主机密钥轮换，可在主机栏探测、比对及确认新指纹。详见 [原生应用使用和验证](../../apps/macos/README.md)。

## 原生客户端功能区

macOS 与 Windows 原生客户端采用同一套工作台约定（详见 [原生工作台交互规范](../../apps/WORKBENCH.md)）：

- **左侧模块导航**：终端、活动、审计、凭据，底部进入设置；设置管理应用偏好、连接、安全、Agent 与同步。
- **主机资源区**：服务来源、搜索、收藏与分组、主机及选中详情；本机与已登记服务都在这里切换。
- **中央工作区**：会话标签、新建、分屏及当前页工具；命令面板、菜单与快捷键通向同一动作。执行、剧本、独立文件和设置可用原生窗口。
- **右侧检查器**：待审批、审批历史、任务摘要与详情；核对归属后才可提交决定。完整任务列表在活动，执行记录在审计。
- **终端下方文件面板**：本机与远端文件、传输队列，跟随发起窗格；独立文件管理保留自由切换两端的能力。
- **底部状态栏**：当前输入目标、服务健康、传输、Agent 和布局；在途任务及待审优先，状态项可回到来源。

平台实现上，macOS 使用 SwiftUI/AppKit，Windows 使用 WinUI 3；终端状态两端均由 Ghostty VT 管理，并通过本地 daemon 使用 SSH 与管理功能。详见 [macOS 构建与验证](../../apps/macos/README.md) 与 [Windows 构建与验收](../../apps/windows/README.md)。

## 安全模型

Agent2SSH 会在执行前对命令和变更操作做风险判定。高风险命令需要审批或显式 `--force` / `force: true`；被判定为 `blocked` 的命令不能绕过。execution gate 可在本机暂停 daemon 的执行入口（所有来源）。

SSH 主机指纹不再要求人工确认。首次连接时会自动信任并写入 `~/.agent2ssh/known_hosts.json`；后续如果同一主机的指纹变化，连接会被阻止。

运行时文件、token、策略、审计日志、代理配置、已知主机指纹和本地密钥都保存在 `~/.agent2ssh/`。不要共享该目录。

## 文档索引

- [CLI 快速入门](./cli-quickstart.md)
- [MCP 快速入门](./mcp-quickstart.md)
- [10 分钟接入剧本](./external-user-10min.md)
- [配置指南](./configuration-guide.md)
- [Web 控制台指南](./web-console-guide.md)
- [Daemon API 快速入门](./daemon-api-quickstart.md)
- [MCP 客户端模板](./mcp-client-templates.md)
- [分支策略（直推 main）](./branch-protection.md)

## 项目与开发文档

- [文档索引](../README.md) — 当前还留在仓库里的文档
- [架构说明](../architecture.md) — 组件、安全模型、传输矩阵与控制面（英文）
- [MCP Tools Reference](../skills.md) — 104 个 MCP 工具定义
- [Skill 分发指南](../skill-distribution.md) — 安装、权限与更新
- [已知问题](../KNOWN-ISSUES.md) — 当前限制与未验证范围（英文）
- [原生构建与版本管理](../RELEASE.md) — 版本策略、CI 产物与验收清单
