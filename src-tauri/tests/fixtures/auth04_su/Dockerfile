FROM debian:12-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends openssh-server procps \
    && rm -rf /var/lib/apt/lists/* \
    && rm -f /etc/ssh/ssh_host_* \
    && useradd --create-home --shell /bin/sh auth04_login \
    && useradd --create-home --shell /bin/sh auth04_target \
    && useradd --create-home --shell /bin/sh auth04_expired \
    && useradd --create-home --shell /usr/sbin/nologin auth04_restricted

COPY start.sh client.sh observe.sh /usr/local/libexec/
COPY sshd_config /etc/auth04_sshd_config
RUN chmod 0755 /usr/local/libexec/start.sh /usr/local/libexec/client.sh /usr/local/libexec/observe.sh

ENTRYPOINT ["/usr/local/libexec/start.sh"]
