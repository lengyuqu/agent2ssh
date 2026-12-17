FROM alpine:3.22
RUN apk add --no-cache bash openssh python3 vim tmux less && \
    adduser -D -s /bin/bash fixture && \
    printf 'fixture:%s\n' "$(head -c 32 /dev/urandom | base64)" | chpasswd
COPY fixture-sshd.sh /fixture-sshd.sh
USER fixture
ENTRYPOINT ["bash", "/fixture-sshd.sh"]
