ARG BUILD_FROM=ghcr.io/home-assistant/aarch64-base:3.21
FROM ${BUILD_FROM}

RUN apk add --no-cache \
        avahi \
        dnsmasq \
        iproute2 \
        iptables \
        iptables-legacy \
        iputils-arping \
        networkmanager-cli \
        nftables \
    && rm -f /etc/avahi/services/*.service

COPY run.sh /run.sh
RUN chmod a+x /run.sh

CMD ["/run.sh"]
