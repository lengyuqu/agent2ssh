# Agent2SSH 帮助总览

Agent2SSH 是本机使用的 SSH 能力层，覆盖桌面操作、CLI 自动化、daemon 持久会话、端口隧道、SFTP 文件传输和 MCP Agent 集成。本页用于快速定位入口、常用命令和安全模型。

## 首次使用

1. 在桌面端 **Host Management** 页面添加主机，或导入 `~/.ssh/config`：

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

## 桌面端功能区

- **Host Management**：添加、编辑、连接、分组和删除主机；主机可绑定跳板机、代理、标签、环境、角色和负责人。
- **Proxies**：管理 HTTP CONNECT 和 SOCKS5 代理配置。代理配置保存在本地 `hosts.json`，主机通过 `proxy_id` 引用。
- **Terminal**：打开 SSH 终端，并可在应用主题、高对比度、Tokyo Night、Dracula、Nord、Solarized Light、Amber 等主题之间切换。
- **Execution**：执行单主机命令和多主机命令，并显示风险预览。
- **Files**：通过 SFTP 浏览和传输文件。页面采用左右双栏，支持路径跳转、目录进入、文件选择、新建目录和双向复制。
- **Tunnels**：创建本地 `-L` 或远程 `-R` 端口转发，并在列表中按主机查看和移除活跃隧道。
- **Activity / Audit**：查看 daemon 实时事件、最近审计记录、拒绝记录和异常提示。
- **Keys**：生成或导入本地 SSH 密钥。
- **Playbooks**：运行可复用命令序列。
- **Approvals**：审批工作台，查看待处理与历史审批并可批量处理。
- **Resident Sessions**：列出 daemon 持有的常驻 shell 会话（`local:<id>`），可关闭；shell 状态跨命令保持。
- **Containers**：发现 Docker / wslc / Apple container 运行时的容器，并可作为 `local:<runtime>:<id>` 的本地执行目标。
- **Config Snapshots / Topology / Recordings**：配置快照与模板、连接拓扑图、终端录制回放。
- **Help**：查看首次使用清单、常用命令、安全说明和文档索引。

## 安全模型

Agent2SSH 会在执行前对命令和变更操作做风险判定。高风险命令需要审批或显式 `--force` / `force: true`；被判定为 `blocked` 的命令不能绕过。execution gate 可在本机暂停非桌面来源的 daemon 执行入口。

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
