# A throwaway Ubuntu server for FirewallLabTests: systemd, sshd, sudo, ufw
# and fail2ban, with three users. Run it with scripts/firewall-lab.sh.
#   deploy   sudo with the password "labpass"
#   nopass   sudo without a password
#   nosudo   no sudo at all
#   reader   sudo without a password for the two read commands only
# Everything it does to its firewall stays inside the container.
FROM ubuntu:24.04
ARG PUBKEY
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
    && apt-get install -y --no-install-recommends systemd systemd-sysv openssh-server sudo ufw fail2ban iptables python3-systemd \
    && rm -rf /var/lib/apt/lists/*
RUN set -e; for u in deploy nopass nosudo reader; do \
        useradd -m -s /bin/bash "$u"; echo "$u:labpass" | chpasswd; \
        install -d -m 700 -o "$u" -g "$u" "/home/$u/.ssh"; \
        echo "$PUBKEY" > "/home/$u/.ssh/authorized_keys"; \
        chown "$u:$u" "/home/$u/.ssh/authorized_keys"; chmod 600 "/home/$u/.ssh/authorized_keys"; \
    done; \
    usermod -aG sudo deploy; \
    echo 'nopass ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/nopass; chmod 440 /etc/sudoers.d/nopass; \
    echo 'reader ALL=(root) NOPASSWD: /usr/bin/cat /etc/ufw/user.rules /etc/ufw/user6.rules, /usr/bin/fail2ban-client banned' > /etc/sudoers.d/reader; \
    chmod 440 /etc/sudoers.d/reader; visudo -cq; \
    printf '[sshd]\nenabled = true\nbackend = systemd\n' > /etc/fail2ban/jail.d/lab.conf; \
    systemctl enable ssh fail2ban
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
