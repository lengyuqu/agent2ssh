# Agent2SSH

[English](README.md) · **简体中文**

Agent2SSH 是给自己和 Agent 共用的本地 SSH 工作台。在 macOS 或 Windows 原生客户端打开终端、传文件、管理主机，也能查看 Agent 的活动和处理审批。原生客户端打开的 SSH 会话由本地 Rust daemon 持有，审批流程也在 daemon 中运行。Agent 通过 MCP 接入，脚本使用 CLI。

## 日常用法

在 macOS 和 Windows 上，双击主机栏顶部的「本机」就能打开默认 Shell，无需先添加 SSH 主机。选择命名环境可以在指定目录和环境变量下启动 Shell。在窗格内打开文件面板即可浏览本机，传输时再选择 SSH 目标。环境选择、审批和录屏见 [macOS 使用指南](apps/macos/README.md#本机终端) 和 [Windows 使用指南](apps/windows/README.md#本机终端)。

1. 打开原生客户端，添加或导入一台 SSH 主机。按主机别名打开终端，用标签和分屏管理多个会话。SFTP 面板跟随当前窗格，复用该窗格的 SSH 连接。
2. 让 Agent 用 MCP 的 `ssh_exec` 工具在同一主机别名上运行 `hostname`。该工具优先走本地 daemon，可以使用同一份主机配置。
3. 策略要求审批时，在原生客户端查看命令和目标，选择批准或拒绝，再到审计视图查看结果。

### CLI

把命令行工具加入 PATH，将 `my-host` 换成已有的主机别名。

```sh
agent2ssh daemon status
agent2ssh host list --json
agent2ssh exec my-host "hostname" --json
```

普通的 `agent2ssh exec` 默认在 CLI 进程内运行。Agent 需要交互式审批时，通过 MCP 接入本地 daemon。 [CLI 快速入门](docs/guides/cli-quickstart.md)

### MCP

在 Agent 客户端将 `agent2ssh-mcp` 注册为 stdio 服务。daemon 尚未运行时，用 `agent2ssh daemon start` 启动。使用 JSON 配置的客户端可以按下面的方式填写。

```json
{
  "mcpServers": {
    "agent2ssh": {
      "command": "agent2ssh-mcp",
      "args": [],
      "env": {
        "AGENT2SSH_SOURCE": "guided-my-agent",
        "AGENT2SSH_BINDING_KEY": "__AGENT2SSH_BIND_my-agent__"
      }
    }
  }
}
```

新增条目时，将两处 `my-agent` 换成唯一的客户端标识。保存个人私有 UTF-8 配置文件，用相同标识运行 `agent2ssh integrate bind my-agent --config "<配置文件绝对路径>"`。CLI 在本机填入占位符，遇到已有绑定会拒绝覆盖。请保留能用的绑定。若 PATH 里找不到程序，填写绝对路径。重载后用空参数调用 `ssh_load_tools` 验证绑定。即使调用被拒绝，工具列表也可能正常显示。Codex 使用 TOML 配置。 [客户端配置模板](docs/guides/mcp-client-templates.md) · [MCP 快速入门](docs/guides/mcp-quickstart.md) · [工具参考](docs/skills.md)

### 让本机 Agent 自行接入

打开**设置 → Agent 集成**，在 MCP 或 Skills 页复制单项或两项合并的提示词，粘贴给同一台机器上的 Agent。即使列表中没有它，它也可以按自身的配置格式和技能目录完成接入。复制不会修改配置。提示词会要求 Agent 保留已有设置，并检查实际加载结果。

需要跟踪结果时，在复制前勾选本机回报。完成后在任一页刷新回报。自报结果与内置检测、身份绑定分开展示。忘记记录会保留配置和已安装的 Skill。CLI 和桌面 daemon 需要使用同一配置目录。

终端里可用 `agent2ssh integrate prompt both --lang zh` 生成相同的提示词。把 `both` 换成 `mcp` 或 `skill` 可选单项，追加 `--with-report` 可请求回报。`agent2ssh integrate reports` 按客户端和组件列出最新记录，`agent2ssh integrate forget <receipt>` 可删除指定回执。

### 本机项目

在项目目录运行 `agent2ssh local exec --host local:pwsh --cwd . "git status --short"`。使用 MCP 时，通过 `cwd` 传入项目的绝对路径。用任务专属的 `reuse_key` 打开常驻会话，后续命令可以沿用切换后的目录和已初始化的工具环境。使用 `local_task` 启动独立后台任务，保留请求 ID 以便断线后查询。[本机执行与常驻会话](skills/agent2ssh/references/local-and-resident.md)

### WebDAV V2 多端同步与备份

**预览构建。** WebDAV V2 尚未完成验收，请在独立配置和专用测试目标试用。手动清除的 SSH 登录密码、删除的分组、代理、片段或剧本可能在下一轮同步时重新出现。主机删除记录写入失败时，即使操作报错也可能已从本机删除，之后又被同步接回。遇到写入结果不明，先在原服务查明回执，各设备暂缓轮换同步口令，否则原回执可能一直无法确认。Windows 原生验收仍待完成。

V2 同步连接、分组、代理、支持的偏好、片段、剧本、档案和共享记忆。默认范围包括可用的连接凭据和可导出的受管密钥。接收端用自己的已解锁凭据库封存材料，并在本机确认 SSH 主机信任。使用导入的连接前，请核对路由和 AI 访问设置。会影响执行或授权的设置需要单独选择。[同步范围与例外](docs/webdav-v2/objects.md)

1. 在所有会写入旧目标的设备上关闭 V1 自动备份。保留 V1 云端对象、原加密口令和上一版应用。退出应用及 daemon 后，分别私下备份各设备的配置目录，保留配对的 `hosts.json`、`secrets.enc` 和受管密钥。应用与 daemon 一起升级。`webdav.dataset.v2` 标识 daemon 能力，应用构建版本、V1 CLI 清单 schema 和本地凭据库格式分别有自己的版本。
2. 打开「设置 → 同步与配置 → WebDAV」并选择 V2。先核对正在管理的服务，再保存 WebDAV 集合 URL、账号和专用路径，例如 `dataset-v2/my-devices/head.a2ssh-v2`。WebDAV 登录密码用于访问服务，同步口令用于加密数据，本地凭据库独立解锁。各服务在自己的机器上保存目标与口令。使用登记服务时，在它的管理窗口选择该服务，并通过 HTTPS 或回环连接使用完整管理权限。
3. 在来源端预览首次接入，核对目标、范围和拟变更项。需要迁移旧档时，先用 V1 界面下载并验证旧桌面备份，或选择 daemon 已配置的 V1 CLI URL。用其下载 ID 在本机预览合并恢复，再发布至 V2。来源端原配对库可用时，可通过 CLI 导入带凭据的旧桌面备份。只有旧档时仍可导入非秘密数据，在所选服务中补录缺项后重新预览。保留 V1 原件供回退。
4. 在第二台设备使用独立凭据库，填入相同的 V2 目标和同步口令，预览并确认接入。按每项冲突提供的选项处理，或暂缓该项并应用无关改动。两端收敛后再同步一次，核对回执及本轮未写同步头。确认目标与范围后再启用本机自动同步。

**备份、恢复与回退。** 历史备份单独保存，创建时不改同步头。选择备份 ID 下载校验，再用该次下载 ID 预览合并恢复。需要替换本机数据时，明确选择范围并核对拟删除项。断线后在原服务按原操作 ID 回查。用该 ID 可以撤销最近一次符合条件的本机应用，云端和其他设备需另行处理。已发出的变更可通过新的 V2 同步修正。要退回旧版，先关闭 V2 自动同步，保留升级后的配置，再将升级前的成套副本恢复至原配置路径，用旧应用及工具打开并核对原 V1 目标。[CLI 命令、回退和复验](scripts/host-context/README.md#webdav-v2-操作与复验)

## 架构

- **原生桌面客户端。** macOS 使用 SwiftUI 和 AppKit，Windows 11 使用 WinUI 3 和 Win2D。两个客户端都用 Ghostty VT 管理终端状态，通过同一套 daemon API 使用 SSH 和管理功能。
- **本地 Rust daemon。** `agent2ssh-daemon` 默认监听 `127.0.0.1:7722`。管理操作走 HTTP，交互终端走 WebSocket，审批和活动走 SSE。浏览器控制台位于 `/console`。
- **共享 Rust 核心。** daemon、CLI、MCP 服务和 Tauri 应用共用 `src-tauri/` 下的 Rust 库。它通过 russh 提供嵌入式 SSH，并负责主机配置、凭据存储和执行策略。CLI 和 MCP 的路由取决于具体操作。
- **本地配置。** 主机配置、凭据、策略和审计记录默认保存在 `~/.agent2ssh/`。多个客户端一起使用时，配置目录和 daemon 地址应一致。 [配置指南](docs/guides/configuration-guide.md)

[架构图和请求路径](docs/architecture.md#surfaces) · [Daemon API](docs/api.yaml)

## 平台支持

当前维护 macOS Apple Silicon（arm64）和 Windows 11 x86-64（x64）两个原生客户端。macOS 0.7.0 是定稿版号，本次不发版。此后停止支持 Tauri 桌面端，现有源码暂时保留。

**Linux 桌面端**目前暂停构建和维护。如果用户认可 Linux 原生客户端方案，并有社区成员愿意接手开发、测试和长期维护，项目会再评估是否支持。通过 SSH 连接 Linux 主机不受影响。

## 构建和运行

| 运行入口 | 获取方式 |
| --- | --- |
| **macOS 原生版 0.7.8** · Apple Silicon | 在源码目录运行 `apps/macos/scripts/build-app.sh release` 生成应用包。CI 构建和验证 arm64 ZIP 与 DMG。 [macOS 构建与启动指南](apps/macos/README.md) |
| **Windows 原生版 0.7.0** · Windows 11 x64 | 解压 CI 产物，运行 `Agent2SSH-Native-0.7.0-win-x64-Setup.exe`。安装程序按当前用户安装，包含 WinUI 和 Rust 工具。[Windows 安装与构建指南](apps/windows/README.md) |
| **历史版本** | 从 [GitHub Releases](https://github.com/lengyuqu/agent2ssh/releases) 查找此前发布的 Tauri 与独立命令行工具包。已有部署可继续使用 CLI、MCP 和 daemon 的浏览器控制台。 [Web 控制台指南](docs/guides/web-console-guide.md) |

可从 GitHub Actions 的 Artifacts 下载对应平台的构建产物。两个包都附带同一份 Rust 源码构建的 CLI、daemon 和 MCP 服务。要用同一次检出的源码构建三个命令行程序，在仓库根目录运行以下命令。

```sh
cargo build --locked --manifest-path src-tauri/Cargo.toml --release --no-default-features --bin agent2ssh --bin agent2ssh-mcp
cargo build --locked --manifest-path src-tauri/Cargo.toml --release --no-default-features --features daemon --bin agent2ssh-daemon
```

产物默认在 `src-tauri/target/release/`。测试主分支上的改动时，使用与原生客户端所用 daemon 同一构建基线的 MCP 二进制。

## 文档

- [文档索引](docs/README.md)
- [Daemon API 快速入门](docs/guides/daemon-api-quickstart.md)
- [Agent Skill](skills/agent2ssh/SKILL.md)
- [已知问题](docs/KNOWN-ISSUES.md)

## 许可证与致谢

Agent2SSH 使用 [Apache 2.0 许可证](LICENSE)。

russh 提供 SSH 传输。项目的终端模型以及部分执行和配置组件参考了 RSSH。原生终端使用 Ghostty VT，跨平台桌面版使用 Tauri、React 和 xterm.js。 [russh](https://github.com/warp-tech/russh) · [Ghostty 许可证](apps/macos/LICENSE-Ghostty.txt)
