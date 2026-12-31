# Build fixture-sshd.Dockerfile as agent2ssh-windows-sshd:local first.
FROM agent2ssh-windows-sshd:local
USER root
RUN apk add --no-cache sudo util-linux-login && ln -s /bin/su /usr/bin/su && \
    echo 'fixture ALL=(root) /usr/bin/id' > /etc/sudoers.d/fixture && \
    chmod 440 /etc/sudoers.d/fixture && visudo -c
ENTRYPOINT ["/bin/sh","-c","ssh-keygen -A >/dev/null && exec /usr/sbin/sshd -D -e -o AllowUsers=fixture -o PasswordAuthentication=yes -o PermitRootLogin=no"]
