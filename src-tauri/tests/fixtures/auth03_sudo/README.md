# AUTH-03 sudo 隔离观测

矩阵版本 2。源码基线为 `37446269f032ae826acc1d35f9e9f4d78971f70b`。真实观测使用 Ubuntu 26.04.1 LTS arm64、sudo 和 sudoers 1.9.17p2（Ubuntu 包 `1.9.17p2-1ubuntu3.2`）、OpenSSH 10.2p1（`2ubuntu3.8`）和默认 sudo PAM 栈。镜像中 `%sudo` 获授权、sudo 有内部 `use_pty`、认证时间戳为 tty 类型、有效期 15 分钟。版本 2 增加独立的容器本地终端实验，复跑脚本仍覆盖版本 1 的 12 项观测。

## 复跑

从本任务 worktree 根目录运行。前提是本地 Docker 和已经获得的 Ubuntu 测试镜像，命令使用本次验证的镜像 ID。若镜像不可用，选择已预配置等价默认策略且含 Bash、OpenSSH 客户端/服务端、sudo/PAM 和 GNU coreutils 的专用 Linux 测试镜像，在复测报告中记录版本与差异。

```sh
bash -n src-tauri/tests/fixtures/auth03_sudo/observe.sh
shellcheck src-tauri/tests/fixtures/auth03_sudo/observe.sh
docker run --rm --pull=never --network=none --hostname localhost --pids-limit 64 \
  -i --entrypoint /bin/bash \
  sha256:87bc20d747c76f1415d20a71ad4708f174c52ba59d158393b9dd237fe13b7182 \
  -s < src-tauri/tests/fixtures/auth03_sudo/observe.sh
```

夹具自行建立合成用户和一次性 SSH 密钥，复用镜像自带策略，sshd 只监听容器内的 127.0.0.1。仅 SSH 公钥认证。无宿主挂载或端口映射。测试中无账户密码配置及验证应答。业务探针只记录启动身份、回显固定测试输入、产生固定输出或短暂等待。起始标记只由探针在目标账户目录中写入，观察者独立计数。预期结果为 12 条 PASS，任一证据断言失败都会返回非零。所有测试数据随容器移除。

## SD01–SD07 支持矩阵

| 案例 | 真实观测与限制 | 对 AUTH-12 的判定 |
| --- | --- | --- |
| SD01 免密规则 | 容器管理员本地通过 sudo 切换为无特权的 `auth03-target`，无需输入，启动 1 次，退出 0。合成普通账户没有 `NOPASSWD` 条目。 | 只支持将管理员观测作为对照。普通账户的 SSH 免密组合未测。 |
| SD01 已有有效认证 | 容器本地 PTY 完成手工验证后，同一 PTY 的 `sudo -n` 无提示，启动 1 次，退出 0；同一账户的新 PTY 仍要求验证，启动 0 次，退出 1。 | 已验证该策略的本地 tty 票据。SSH 同连接不同通道和其他票据配置未测。 |
| SD02 常规验证 | 观察者确认策略允许确切命令。SSH 公钥登录后，`-n` 返回 1 并报需要验证；无 SSH PTY 的交互尝试返回 1 并报当前缺少终端；SSH PTY 出现登录账户提示，等待期间启动 0 次。独立的容器本地 PTY 中，验证前 0 次，手工成功验证后以 `auth03-target`（UID 1002）准确启动 1 次并退出 0。 | 容器本地手工验证已实测。经 SSH 手工成功验证未测。当前非交互 exec 与通用 PTY 缺少可识别所需认证接收方的边界，托管式口令输入暂不支持。 |
| SD03 无权 | 独立策略查询显示不允许本条命令，业务 0 次。实际 SSH exec 同样显示需要密码并返回 1，和已授权组合相同。 | 已知无权时结束。只有非交互文字和退出码时保留“认证或授权未完成”。 |
| SD03 账户受限、单次验密失败 | 合成过期账户由 SSH PAM 在登录阶段拒绝，退出 255，业务 0 次。容器本地 PTY 中一次手工错误输入触发 PAM 拒绝，操作者在第二次提示时取消，没有再次答复。sudo 报告一次错误，退出 1，业务 0 次。登录成功后的 sudo PAM 账户限制未测。 | 已知 SSH 登录失败与 sudo 错误分开处理。标准终端可重新提示，实验只发生一次错误输入。 |
| SD04 其他认证账户、额外因素、未知挑战 | 默认镜像无该专属策略和预设挑战，未测。 | 暂不支持托管。保留不同账户与未知挑战的语义，禁止沿用登录密码。 |
| SD05 取消、等待过期、断线 | 等待提示出现后，分别以 TERM 停止 SSH 客户端、让客户端 3 秒计时到期、以 KILL 模拟客户端突失。对应本地状态 255、124、137，独立探针均为 0 次；另一个普通 SSH 探针在运行后断线，观察者记录 1 次，客户端未获得远端最终状态。 | 可确认业务未派发时记录零次。离开等待状态的客户端观测不作为服务端完成证明。远端结果不明时保留未知，查询原任务，禁止重放。实际 daemon 取消、nonce 过期与独占通道留存未测。 |
| SD06 非零退出与仿真提示 | 普通 SSH 和管理员 sudo 对照各退出 1、启动 1 次。业务 stderr 发出与真实等待相同的登录账户提示。非 PTY 普通 SSH 与本地 sudo 对照保留合成二进制 stdin、两行尾 LF、stdout 和独立 stderr。强制 SSH PTY 使业务 stderr 进入 stdout。 | 可以采纳分流和误判证据。托管验密与业务 stdin 的组合未建立隔离，派发前拒绝。SSH PTY 的输出必须如实标为合流。业务原始退出码只在已知业务启动时解释为业务退出。 |
| SD07 交付 | 本矩阵和测试包含真实 sudo/PAM、真实回环 OpenSSH、合成数据及模拟的业务文本/客户端突失。未运行产品 Rust、daemon、MCP 或图形界面。 | 本次没有可开启产品托管 sudo 的组合。AUTH-01 和 AUTH-13 可采纳上述错误与状态边界。 |

当前源码中 SSH keyboard-interactive 由 SSH 用户认证回调产生，`PromptWaiter` 对已登记的 nonce 单次投递，应答来源边界始于调用方已有的协议阶段。普通 exec 的请求成功是 SSH exec ACK，随后写业务 stdin 和 SSH EOF。ACK 不能证明目标业务已开始，普通 stdout 与扩展流 stderr 也不能证明来自 sudo、PAM 或业务程序。启用 SSH PTY 不会解决来源归属，测试观察者掌握的计数和策略均来自夹具内部，不是产品可用的控制信号。

## 本地终端补测条件

使用同一镜像的新断网容器和可信独占终端。操作者在容器内为本次实验建立 sudo 策略已授权的非 root 合成账号，以及只执行身份探针的非 root 目标账户。沿用镜像自带的 sudoers、PAM 和票据设置。观察者在等待输入和命令退出后分别读探针计数。先核对冷态 `sudo -n`，再在标准 sudo 提示中手工验证一次。分别核对同一 PTY 与新 PTY 的 `sudo -n`，随后只清本合成账户的票据，手工错误输入一次并用 Ctrl+C 取消。此补测使用的是真实 Linux sudo/PAM，本地容器 PTY 和 Agent2SSH 经 SSH 的托管认证是两条路径。

行为参考 [sudo(8)](https://man7.org/linux/man-pages/man8/sudo.8.html)、[sudoers(5)](https://man7.org/linux/man-pages/man5/sudoers.5.html) 和 [OpenSSH ssh(1)](https://man.openbsd.org/ssh)。
