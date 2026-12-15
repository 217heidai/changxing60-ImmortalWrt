# Ubuntu 26.04 LTS arm64 root filesystem for the changxing60 (exported with `docker export`, not run as a container)
# Pin by digest when refreshing: ubuntu:26.04@sha256:<digest> (tag alone is mutable).
FROM ubuntu:26.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
    systemd systemd-sysv systemd-timesyncd systemd-resolved udev dbus kmod \
    iproute2 iputils-ping net-tools nftables dnsmasq-base ethtool \
    openssh-server busybox-static \
    wpasupplicant hostapd iw wireless-regdb rfkill bluez \
    ca-certificates curl wget nano vim-tiny less htop sudo bash-completion \
    libcap2-bin locales tzdata e2fsprogs dosfstools file procps psmisc lsof strace usbutils pciutils \
 && rm -rf /var/lib/apt/lists/*
# ubuntu account ships with a locked password (no default credential);
# set one as root on first boot before relying on sudo/ssh password auth.
RUN sed -i 's/^# *\(en_US.UTF-8\|tr_TR.UTF-8\)/\1/' /etc/locale.gen && locale-gen \
 && ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime && echo Asia/Shanghai > /etc/timezone \
 && echo changxing60 > /etc/hostname \
 && (id ubuntu >/dev/null 2>&1 || useradd -m -s /bin/bash ubuntu) \
 && usermod -aG sudo ubuntu && usermod -L ubuntu \
 && printf 'LABEL=changxing60root / ext4 defaults,noatime 0 1\n' > /etc/fstab
