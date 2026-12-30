# AUTH-04 Linux su / PAM 手工验证

夹具用 Debian 12 的原装 util-linux、PAM 和 OpenSSH。运行容器没有外部网络、宿主机挂载或发布端口，SSH 只接受容器内回环上的临时公钥登录。目标账户均为普通账户。镜像构建从 Debian 仓库安装软件包，运行时生成短期 SSH 测试密钥，存放于该容器的 tmpfs。

## 准备

在工作树根目录执行，固定一个本次专属的实例名。第二个宿主终端使用相同的变量名和实例名。

```sh
docker build -t a2s-auth04-su:local src-tauri/tests/fixtures/auth04_su
container=a2s-auth04-su-manual
docker run --rm -d --name "$container" --network none \
  --tmpfs /run/auth04:rw,nosuid,nodev,noexec,mode=0755 a2s-auth04-su:local
docker exec "$container" /usr/local/libexec/client.sh -T auth04_login@127.0.0.1 'id -un'
docker exec "$container" su --version
docker exec "$container" dpkg-query -W util-linux libpam-modules openssh-server
docker exec "$container" grep -Eh '^[^#[:space:]]' /etc/pam.d/su \
  /etc/pam.d/common-auth /etc/pam.d/common-account /etc/pam.d/common-session
```

准备三份一次性虚构测试输入。操作者在各自 `passwd` 的独占终端设置并确认。输入仅用于此容器的临时普通账户，不记录口令应答值、密钥或哈希。Debian 原装 PAM 配置保持不变，`chage` 仅设置容器内的合成账户状态。

```sh
docker exec -it "$container" passwd auth04_target
docker exec -it "$container" passwd auth04_restricted
docker exec -it "$container" passwd auth04_expired
docker exec "$container" chage -E 1 auth04_expired
docker exec "$container" getent passwd auth04_login auth04_target auth04_restricted auth04_expired
```

## 操作和判据

每一行用一条独立连接和一个新的探针编号。交互时只由操作者应答一次。每次 `ssh` 结束后立即查看 `$?`。另一终端通过 `docker exec "$container" cat /run/auth04/observations/<编号>` 观察业务探针的启动次数、真实 UID、信号和完成状态，等待阶段与明确拒绝应没有观察文件。观察文件供夹具操作者独立核对，远端程序输出可以伪装成相同文本。

```sh
docker exec -it "$container" /usr/local/libexec/client.sh -tt auth04_login@127.0.0.1 \
  "id -un; su auth04_target -c '/usr/local/libexec/observe.sh pty-io io'"
```

- `pty-io` 在初始 `Password:` 提示等待时确认业务零次。正确应答后身份切换为 `auth04_target`，业务出现一次。探针自己也会打印 `Password:`。等到探针明确提示业务输入后，只输入标记 `auth04-business-input`，结束应显示 `business-input=marker` 和状态 0。探针只记录结果分类。
- 分别用 `auth04_absent`、`auth04_restricted` 和 `auth04_expired` 替换目标，用 `absent ok`、`restricted ok`、`expired ok` 更换探针。不存在的目标无需输入，受限账户使用其自身合成输入，账户过期使用其自身合成输入。观察业务次数应为零，结合已知账户配置辨析错误层。对 `auth04_target` 使用新探针 `wrong ok`，故意作一次错误应答，结束后停止。
- 用 `-T -n` 在同一程序运行 `no-input ok`。记录 stdin EOF、PAM 提示及退出分流。用实际已登录的账户直接运行 `/usr/local/libexec/observe.sh split-control nonzero` 作为对照，容器外分别重定向 SSH 的 stdout 和 stderr，确认标记分流和状态 37。
- 若要观察无远端 PTY 的同一会话，宿主使用 `docker exec -it`，再从本地终端运行 `client.sh -T`。本地终端先用 `stty -g` 保存状态、用 `stty -echo` 关闭本地回显，结束后恢复原值。保留独占终端，输入仍由操作者提供。可在容器内先把 SSH 自身的 stdout 和 stderr 重定向到 `/run/auth04/observations/` 下两个新文件，并从第二个终端查看无输入值的提示和输出。用 `no-pty-io io` 检查业务是否使用同一个 stdin，用 `no-pty-nonzero nonzero` 检查真实非零退出。这个步骤只应在该回环夹具里运行。
- 用新编号 `cancel ok` 等待认证后按 Ctrl-C。用 GNU `timeout --foreground 5s` 包住同一个容器内 SSH 命令并使用 `timeout ok`，不输入任何内容。另一个终端在这两种情况下检查 `docker exec "$container" ps -C su -o pid,ruser,euser,tty,args` 和观察文件。区分客户端退出、业务零次、远端进程是否消失。
- 使用 `disconnect hold` 的新连接。在探针打印 `business-start` 后，以 SSH 退出转义（行首 `~.`）断开 PTY 客户端。无远端 PTY 时用另一个容器终端识别并结束该探针独占的 SSH 客户端进程。再核对探针观察文件。若客户端没有收到退出状态，客户端的业务结果应标为未知。容器内旁路观察证据只用于解释该次实验。
- 可在容器内用 `client.sh -M -S /run/auth04/keys/mux -fN auth04_login@127.0.0.1` 建立 OpenSSH 主连接。让两个独立终端分别加 `-S /run/auth04/keys/mux -tt` 并启动 `mux-a ok` 与 `mux-b nonzero`。两边都等待时取消 A，确认 B 仍等待，随后只在 B 手工应答。用 `-O check` 检查主连接，最后用 `-O exit` 关闭。
- 在普通口令场景完成后，用 `docker exec "$container" chage -d 0 auth04_target` 让合成目标账号进入强制改密状态。用 `change-required ok` 观测挑战。出现改密对话后取消，记录业务次数并保留改密前的观察。OTP 与其他 PAM 堆栈需要相应系统装好模块和合成二次因素，当前夹具无需安装它们。

下面的命令让 SSH 客户端自己分别处理 stdout 和 stderr，避免外层 Docker TTY 将两个流合并。先在第二个终端确认 `/run/auth04/streams.err` 有认证提示，再回到第一个终端输入。PTY 对照把 `stty -echo` 交由 SSH 自行处理，把 `-T` 改为 `-tt` 并使用新的探针编号和文件名。

```sh
docker exec -it "$container" sh -c '
  saved=$(stty -g)
  trap "stty $saved" EXIT
  stty -echo
  /usr/local/libexec/client.sh -T auth04_login@127.0.0.1 \
    "su auth04_target -c \"/usr/local/libexec/observe.sh streams nonzero\"" \
    >/run/auth04/streams.out 2>/run/auth04/streams.err
'
printf 'ssh_exit=%s\n' "$?"
docker exec "$container" cat /run/auth04/streams.out
docker exec "$container" cat /run/auth04/streams.err
```

最后执行 `docker stop "$container"`。以 `--rm` 创建的容器和 tmpfs 会一并删除。镜像只包含空的测试账户模板和脚本。若镜像标签仅用于本次，可用 `docker image rm a2s-auth04-su:local` 清理。

以上步骤用于手工兼容性观察。PTY 的提示、关闭回显和业务标记都没有独立的可信身份绑定。非 PTY 即使有 stdout/stderr 分流，也可能由同一 stdin 先后承担认证和业务。托管能力需要另有可信的认证边界和输入隔离证据。
