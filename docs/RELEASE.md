# 原生构建与版本管理

CI 构建 macOS arm64、Windows x86-64 原生客户端和独立 Linux x86-64 daemon。GitHub Actions 保存构建产物，CNB 只检查文档。

0.7.8 是最后一个保留 Tauri 源码的版本，后续版本将移除这部分代码。桌面发行物使用原生客户端。Intel Mac、Windows ARM 和独立 CLI 安装包暂停构建。macOS 本次包为 ad hoc 签名，未经 Apple 公证，首次启动可能需要在系统设置中允许。

Linux 桌面端暂停构建和维护。如果用户认可 Linux 原生客户端方案，且社区有人愿意接手开发、测试与持续维护，项目会重新评估 Linux 桌面支持。此范围不影响 Linux 作为 SSH 目标主机。

## 1. 版本策略

| 组件 | 当前版本 | 版本来源 |
| --- | --- | --- |
| macOS 原生客户端 | 0.7.8 | [Info.plist](../apps/macos/Info.plist) 的 `CFBundleShortVersionString` |
| Windows 原生客户端 | 0.7.8 | [WinUI 项目](../apps/windows/App/Agent2SSHNative.csproj) 的 `Version` |
| CLI、daemon、MCP server | 0.7.8 | [Cargo.toml](../src-tauri/Cargo.toml) 的 `package.version` |

两个应用各自管理版本号。只升级 Mac 客户端时，无需修改 Windows、Rust 包、Tauri 或前端版本。Mac 包使用完整提交历史确定递增构建号，并用 `Agent2SSHHelperVersion` 记录同一提交构建的 Rust 工具版本。Windows 的 [打包脚本](../apps/windows/scripts/build.ps1) 从 WinUI 项目读取版本。`versions.json` 的 `appVersion` 为客户端版本，`informationalVersion` 追加提交号和可选的 `.dirty` 标记。CLI、daemon、MCP 使用共享 Rust 版本。Windows x64 的交付物为 [EXE 安装包](../apps/windows/scripts/package-installer.ps1) 与校验文件。本机可另用 `-Archive` 生成便携 ZIP。

daemon API 版本跟随共享 Rust 包，变更时同步核对 `docs/api.yaml` 和命令契约。MCP 协议版本独立。破坏性变更应在 CHANGELOG 中明确说明。

## 2. 原生构建检查清单

### 2.1 构建前

- [ ] 检查应用版本、构建号并更新 CHANGELOG。
- [ ] 在目标提交上确认 [CI](../.github/workflows/ci.yml) 的 `macOS native (arm64)`、`Windows native (x64)` 和 `Linux daemon (x86-64)` 均通过。主分支推送、面向主分支的 PR 及手动触发都会运行这三项。
- [ ] 两个平台都从同一提交构建随包工具，使用 Cargo 的 `--no-default-features`，daemon 启用 `daemon` 特性。验证 Rust 契约、运维命令和端到端测试。
- [ ] Mac 按 [原生发行说明](../apps/macos/RELEASE.md) 验证 Swift 测试、回环 SSH、空配置首次启动、架构与打包往返。CI 生成 ad hoc 包，更新源留空。
- [ ] Windows 按 [原生构建指南](../apps/windows/README.md) 验证 WinUI 发布目录、Ghostty、模型测试和 x64 可执行文件。图形冒烟测试需要已登录的 Windows 桌面。
- [ ] 完成下方文档检查。

### 2.1.1 文档精炼与对齐关

约定：**发版前必须过这一关**。工作树里的文档只保留「描述当前产品」的内容；已完成的设计、调查与回归记录归 git 历史。判据是脚本 + 人工抽查，两者都过才算通过。

自动判据（失败即阻断发版）：

```bash
python3 scripts/check-docs.py --verbose
```

它检查三件事，任一不满足即返回非零：

| 检查 | 通过标准 |
| --- | --- |
| 内部 Markdown 链接 | 断链 0（行内 `[..](x.md)` 与引用式链接都算） |
| 历史文档残留 | `docs/plans/`、`docs/reports/` 不持有 Markdown 文件 |
| 孤儿文档 | `docs/` 下除入口文件外，每篇都被至少一篇文档链接到 |

人工抽查（脚本判断不了的部分）：

- [ ] 新增或改动的文档已挂进 `docs/README.md` 的导航，入口描述仍然准确
- [ ] 文档中引用的默认值、环境变量、命令行开关与代码一致；改动涉及的条目逐条抽查（例：`/shutdown` 在 macOS 上默认 403、停止的 8 秒宽限、`--allow-unbound-graceful` 仅 macOS）
- [ ] 被替代的说明就地删除，不叠加「已废弃」段落；要留历史就写进 commit message 或 CHANGELOG，不写进指南
- [ ] 入口文件体积没有失控：`README.md`、`AGENTS.md`、`docs/KNOWN-ISSUES.md` 相对上一版没有明显增长（`--verbose` 会打印按体积排序的表）

> 为什么是这三条自动判据：2026-11-26 的文档清理把 80 篇 Markdown 收到 28 篇（删掉的部分占总量 63.7%），同时引入了 1 处指向已删报告的断链。断链、历史残留、孤儿文档正是那次清理暴露的三个失效面，所以它们被固定成可复算的判据，而不是一句「注意文档质量」。

### 2.2 CI 产物

在对应 GitHub Actions 运行记录的 Artifacts 中下载 `Agent2SSH-Native-arm64` 或 `Agent2SSH-Native-win-x64`。工作流只有代码读取权限，不响应 Release 事件，不创建标签，不上传发布附件，也不生成在线更新清单。

| 平台 | 包与校验文件 |
| --- | --- |
| macOS arm64 | `Agent2SSH-Native-arm64.zip`、`Agent2SSH-Native-arm64.dmg`、`build-info.json`、`SHA256SUMS-macos-arm64.txt` |
| Windows x86-64 | `Agent2SSH-Native-0.7.8-win-x64-Setup.exe`、同名 `.exe.sha256` 校验文件 |
| Linux x86-64 daemon | `agent2ssh-daemon-0.7.8-linux-amd64.tar.gz`、`SHA256SUMS-linux-amd64.txt` |

### 2.3 校验和验证

解压对应的 Actions 产物后，在产物目录中验证。Mac 清单也包含 `build-info.json`。

```sh
shasum -a 256 -c SHA256SUMS-macos-arm64.txt
```

```powershell
$setup = './Agent2SSH-Native-0.7.8-win-x64-Setup.exe'
$expected = (Get-Content "$setup.sha256" -Raw).Split(' ')[0]
if ((Get-FileHash $setup -Algorithm SHA256).Hash -ne $expected) {
    throw 'Windows installer checksum mismatch'
}
```

### 2.4 本机验收

- [ ] 在没有安装 Agent2SSH Native 的测试账户中运行 [安装测试](../apps/windows/scripts/test-installer.ps1)。传入 `-Package` 发布目录与 `-Setup` 安装包路径，验证安装、开始菜单、覆盖修复、逐文件哈希和卸载保留用户文件。使用已登录的桌面和 Docker OpenSSH 测试环境时，可在 `pwsh -STA` 下添加 `-Launch`，从安装目录启动 WinUI，复核帮助与诊断页的实际版本。

- [ ] 对照构建提交，复核 Mac 的 `build-info.json`、Windows 包内的 `versions.json` 及两个校验清单。
- [ ] 在对应平台验证应用启动、随包工具、更新与回退。保留已安装版本和用户配置的备份。
