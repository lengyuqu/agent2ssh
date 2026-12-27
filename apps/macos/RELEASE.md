# Agent2SSH Native 发行与验收

日常开发仍用 `scripts/build-app.sh release` 生成更新源留空的本地包。它默认使用 ad hoc 签名。`scripts/verify-release.sh` 仍能离线验签、往返解包和运行本机夹具。需要配置正式更新源时，使用独立的发行入口。

## 本机 ZIP 和 DMG

在完整 Git 历史中，原生构建号默认取 HEAD 可达的提交数，后继提交的构建号会递增。同一提交重打包、使用浅克隆或需要高于某个已安装构建号时，为该次构建指定 `AGENT2SSH_NATIVE_BUILD_NUMBER`。构建号必须为无前导零的正整数。关于与帮助的版本区及更新区都能核对版本、构建号和完整提交。含本地修改的构建也可运行，界面会标记本地修改。应用版本取自 `Info.plist` 的 `CFBundleShortVersionString`。构建脚本把共享 Rust 工具版本单独写入 `Agent2SSHHelperVersion`。例如应用 0.7.0 可随附 0.6.0 版 CLI、daemon 和 MCP。旧包没有该字段时按旧版同号规则核对。

从干净工作树构建 arm64 本机包，输出目录放在工作树之外。整个流程可使用现有的本机 ad hoc 构建。

```sh
A2S_REVISION="$(git rev-parse HEAD)"
apps/macos/scripts/build-app.sh release
python3 -B apps/macos/scripts/package-local.py \
  --app "$PWD/apps/macos/.build/Agent2SSH Native.app" \
  --revision "$A2S_REVISION" --output "$A2S_NEW_OUTPUT"
```

已有候选 ZIP 时直接运行以下命令。可选的 `--sha256` 核对上游交接清单中的 ZIP 摘要。输出目录须尚未创建。

```sh
python3 -B apps/macos/scripts/package-local.py \
  --zip "$A2S_CANDIDATE_ZIP" --sha256 "$A2S_CANDIDATE_SHA256" \
  --revision "$A2S_REVISION" --output "$A2S_NEW_OUTPUT"
```

交接时一并提供 `Agent2SSH-Native-arm64.zip`、`Agent2SSH-Native-arm64.dmg`、`build-info.json` 和 `SHA256SUMS`。现有 ZIP 的内容逐字节保留。脚本在临时目录解包、创建和只读挂载 DMG，再复制应用，核对完整应用内容、严格签名、arm64、版本、构建号、源码提交和二进制摘要。包需来自干净源码，使用空白的原生更新配置。复跑离线验收可用 `python3 -B apps/macos/scripts/m11-06-live.py --app "$A2S_TEST_APP" --revision "$A2S_REVISION"`。

接收方应先核对来源及摘要，再把挂载的应用复制到隔离目录核对。操作完成后卸载此 DMG。

```sh
cd "$A2S_NEW_OUTPUT"
shasum -a 256 -c SHA256SUMS
A2S_CHECK_DIR="$(mktemp -d)"
mkdir "$A2S_CHECK_DIR/mount"
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$A2S_CHECK_DIR/mount" Agent2SSH-Native-arm64.dmg
ditto "$A2S_CHECK_DIR/mount/Agent2SSH Native.app" "$A2S_CHECK_DIR/Agent2SSH Native.app"
hdiutil detach "$A2S_CHECK_DIR/mount"
codesign --verify --deep --strict "$A2S_CHECK_DIR/Agent2SSH Native.app"
/usr/libexec/PlistBuddy -c 'Print :Agent2SSHSourceRevision' "$A2S_CHECK_DIR/Agent2SSH Native.app/Contents/Info.plist"
```

提交应与 `build-info.json` 的 `revision` 一致。在目标 Mac 安装前按现有退出保护关闭旧应用，保留原包以便回退，再核对更新页的已安装版本。首次启动、Finder 和 Gatekeeper 在目标 Mac 上验收。

## 正式发行输入

- 发布者管理的 HTTPS `native-update.json` 地址。原生 ZIP 和清单位于同一目录。不会复用 Tauri 的更新清单。
- 与已发布原生客户端内置公钥匹配的 Ed25519 私钥。公钥文件包含一行 base64，私钥文件由发布者单独提供，属主可读且不能被其他用户读取。工具核对配对关系，不输出私钥。首次配置可由发布者用 `NativeUpdateFeed key <new-private-file>` 生成一对，保存其输出的公钥。请勿在日常测试、临时夹具或单次更新中替换生产密钥。
- Apple Developer Team ID、已安装的 Developer ID Application 证书指纹和已配置的 notarytool Keychain profile。身份须为证书的 40 位十六进制指纹。使用其他 Keychain 时通过 `--keychain` 明确指定。预检核对本机签名身份、Xcode 的 notarytool 和 stapler。Apple 在提交时验证公证 profile。[Apple 的 Developer ID 指南](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements/) · [公证流程](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow/)
- 大于已发行构建的正整数构建号、上一发行构建号和 UTF-8 发布说明。首次正式发行的上一构建号填 0。工具从干净的 Git 工作树构建，保留源码版本与对应侧车版本。

以下命令从仓库根目录执行。变量由发行人员本地提供，输出目录须为尚未创建的路径。

```sh
python3 -B apps/macos/scripts/official-release.py dry-run
python3 -B apps/macos/scripts/official-release.py preflight \
  --feed-url "$A2S_NATIVE_FEED_URL" --public-key-file "$A2S_NATIVE_PUBLIC_KEY_FILE" \
  --build "$A2S_NATIVE_BUILD" --previous-build "$A2S_NATIVE_PREVIOUS_BUILD" \
  --team-id "$A2S_APPLE_TEAM_ID" --identity "$A2S_DEVELOPER_ID_FINGERPRINT" \
  --notary-profile "$A2S_NOTARY_PROFILE" --update-private-key "$A2S_NATIVE_PRIVATE_KEY_FILE" \
  --notes "$A2S_NATIVE_RELEASE_NOTES" --output "$A2S_NATIVE_OUTPUT"
```

dry run 可在没有凭据时运行并显示缺项。如已构建同一修订版的 NativeUpdateFeed，可在预检中追加 `--update-tool "$A2S_NATIVE_UPDATE_TOOL"` 以核对公私钥配对。准备好正式输入后，发行人员把上面命令的 `preflight` 换成 `release`，并追加 `--confirm-notary-submission`。仅此模式执行带安全时间戳的 Hardened Runtime 签名并提交给 Apple，先签四个 helper，再签主应用。工具核对 Apple 证书种类、Team、arm64、主应用与侧车版本。收到 `Accepted` 后装订票据，并对装订后的应用重新生成 ZIP。它重新解包，核对严格签名、票据、Gatekeeper 发行检查及最终 ZIP 对应的签名清单。脚本保存 Apple 公证日志，供发行人员检查警告与提交状态。[Apple 签名和公证要求](https://developer.apple.com/documentation/security/resolving-common-notarization-issues) · [Apple 发行打包指南](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution)

本地产物包含 `Agent2SSH-Native-arm64-<build>.zip`、`native-update.json`、`SHA256SUMS`、`build-info.json` 和 `notary-log.json`。下载或拷贝这些产物到另一台符合最低版本的 Mac 后，可使用以下命令独立复验。该步骤不需要签名或公证凭据，系统的票据与 Gatekeeper 复核可能访问 Apple 服务。

```sh
python3 -B apps/macos/scripts/official-release.py verify \
  --feed-url "$A2S_NATIVE_FEED_URL" --public-key-file "$A2S_NATIVE_PUBLIC_KEY_FILE" \
  --build "$A2S_NATIVE_BUILD" --team-id "$A2S_APPLE_TEAM_ID" \
  --update-tool "$A2S_NATIVE_UPDATE_TOOL" --output "$A2S_NATIVE_OUTPUT"
```

发行人员单独完成上传。先部署版本化 ZIP 并核对公开下载字节，再替换更新清单。正式验收使用测试发行通道和一次性安装位置验证首次启动、N→N+1、原生更新退出保护及备份回退。若 Apple 拒绝或超时，使用已输出的 submission ID 查询状态和日志，再决定是否提交新的构建。代码签名和清单验证均以最终交付 ZIP 为准。

## 无生产凭据的验收

运行候选包的后台验收时，使用已安装 Paramiko 的 Python 环境和同一修订版的 NativeUpdateFeed。

```sh
swift build --package-path apps/macos --disable-automatic-resolution --jobs 3 --product NativeUpdateFeed
A2S_NATIVE_UPDATE_TOOL="$(swift build --package-path apps/macos --show-bin-path)/NativeUpdateFeed"
python3 -B apps/macos/scripts/m8-06-live.py --app "$A2S_TEST_APP" --tool "$A2S_NATIVE_UPDATE_TOOL"
swift test --package-path apps/macos --disable-automatic-resolution --jobs 3 \
  --filter 'NativeUpdateTests|ApprovalNotificationTests|PM09NotificationRouteTests'
```

后台验收用一次性密钥、独立 HOME 与 profile。在临时目录严格验签完整 ZIP，核对签名错误、篡改 ZIP 和 ad hoc 正式发行拒绝，再模拟交换失败并复验回退。回退完成后向同一 daemon PID 和 MCP 进程发请求。凭据夹具以临时替身模拟 Keychain 可用和不可用，验证原生包内的 daemon 在第一次保存及进程重启后通过密码连接回环 SSH，私有钥匙文件不可用时拒绝改写，恢复同一钥匙后重新连接。系统 Keychain 和系统通知的验收条件见下节。

前台由 INT 持共享 UI 锁串行验收。使用现有的共享交接根目录及尚未创建的输出目录。

```sh
python3 -B apps/macos/scripts/m8-06-live.py --app "$A2S_TEST_APP" --tool "$A2S_NATIVE_UPDATE_TOOL" \
  --ui --lock-root "$A2S_HANDOFF_ROOT" --out "$A2S_UPDATE_EVIDENCE"
```

如果后台验收已完成，可直接运行 `native-update-fixture.py --app ... --tool ... --out ... --lock-root ... --ui --quit-guard`。前台覆盖下载取消、安装弹窗取消、打开 SSH 终端时阻止退出、失败后重新启动旧应用、真更新重启和 daemon/MCP 存活。

## 系统终端和通知验收

| 项目 | 验收条件 | 检查内容 |
| --- | --- | --- |
| Docker | 已由测试人员启动的独立 Docker 引擎和临时容器 | 运行 INT 的 Docker 夹具。从容器页点「在终端中打开」，在 Terminal.app 内核对临时容器标记；同名重建后旧行被拒绝；关闭窗口不修改引擎设置。 |
| Kubernetes | 独立的临时测试集群和测试 macOS 账号 | 用一次性 kubeconfig，仅包含该测试 context。GUI 与实际 Terminal.app 中的 `kubectl config current-context` 都应返回此 context，因为终端窗口不会继承所有 GUI 环境。创建非 default 的独立 namespace 和一个双容器 Pod，为两容器分别设置不同的 `A2S_PROBE_MARKER`。 |
| 系统 Keychain | 独立 macOS 测试账号或专用测试 Keychain | 使用一次性密码 SSH 夹具核对第一次保存、进程重启及再次连接均无需手动解锁。按实际 Keychain 访问策略记录拒绝和失联结果，清理此次测试记录。 |
| 系统通知 | 隔离的签名包和 macOS 测试账号，已准备回环 SSH 审批夹具 | 从「设置 → 诊断」通过 `settings-notifications-toggle` 请求通知权限。分别验证系统拒绝、允许、点击只定位、锁屏需要解锁、解锁后出现人工核对，以及取消、过期或 daemon 变化时没有执行。 |

Kubernetes 在「活动 → 容器」选择 Kubernetes，确认显示 context、namespace、Pod 和具体容器。分别打开两个容器，在真实 Terminal.app 中执行 `printf '%s\n' "$A2S_PROBE_MARKER"`，核对命中各自的标记。刷新前将测试 Pod 同名重建，再尝试打开旧结果，应提示目标变化。试验结束由测试人员清理此次自行创建的 namespace 和测试账号中的一次性 kubeconfig。不要依赖现有系统默认 context。

通知测试使用唯一合成命令和输出标记。在系统横幅点击批准或拒绝后，应用的 `approval-notification-review` 必须先显示原始请求，且无论从横幅正文、按钮或通知中心点击，都只在应用内按 `approval-notification-confirm` 后才提交决定。核对回环 SSH 输出和审计条数，避免把应用内模拟入口当作已验证操作系统投递。

## 同一候选包的长稳与系统检查

使用装有 `websocket-client` 和 `paramiko` 的 Python 3.9+，并提供同一源码修订构建的 NativeUpdateFeed。每次复跑指定新的输出目录，留下各阶段日志和 `summary.json`。

```sh
swift build --package-path apps/macos --jobs 3 --disable-automatic-resolution --product NativeUpdateFeed
TOOL="$(swift build --package-path apps/macos --show-bin-path)/NativeUpdateFeed"
python3 -B -u apps/macos/scripts/m9-06-live.py --app "$APP" --tool "$TOOL" --out "$NEW_EVIDENCE_DIR"
```

默认用候选包内的 daemon 和真实 OpenSSH 复验 120 秒空闲存活、12 轮双终端与文件往返、回环黑洞检测、事件订阅恢复和资源回收。可以通过 `--seconds` 和 `--cycles` 加长验证，或以 `--transport-only` 单跑传输。加入 `--swift-live` 后使用当前源码的 Workspace 连接同一候选包的 daemon，向 AppKit 观察器注入模拟唤醒和路径变化，核对事件、状态和草稿，验证终端断开后由用户操作打开新连接。

安装前提检查覆盖目标系统版本、arm64、包内可执行文件、严格签名及空 profile 的首次服务启动。发行脚本复验签名 ZIP、预检和隔离目录的失败交换及回退。需要核对 AppKit 安装和退出保护时，加入 `--ui --lock-root "$HANDOFF_DIR"`，由现有更新夹具获取共享锁，测试候选副本。物理睡眠唤醒、真实系统网络切换、最低版本 macOS 上的 Finder 安装以及正式签名与公证需要单独验收。
