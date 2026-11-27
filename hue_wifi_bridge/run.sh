#!/usr/bin/with-contenv bashio
# shellcheck shell=bash
#
# Hue Wi-Fi Bridge Link
#
# Wi-Fi client interfaces can't be put in a normal layer-2 bridge, so this
# builds a "proxy-ARP pseudo-bridge" instead:
#
#   * The Hue Bridge on Ethernet gets an address from your Wi-Fi LAN subnet
#     (handed out by a tiny DHCP server that only listens on Ethernet), with
#     your real router as its gateway.
#   * The Pi answers ARP on Wi-Fi for the Hue Bridge's address, and answers
#     ARP on Ethernet for every other LAN address, then routes between them.
#   * An mDNS reflector copies the bridge's Bonjour (_hue._tcp) adverts onto
#     Wi-Fi so phones running the Hue app discover it.
#
# To everything else on the network the Hue Bridge looks like a normal LAN
# device at bridge_ip. No NAT, no port forwarding.

# bashio turns on errexit and pipefail. This script expects many commands to
# fail harmlessly (deleting entries that don't exist, "is it there yet?"
# checks piped into grep -q), and those must not kill the add-on.
set +o errexit +o errtrace +o pipefail

readonly CHECK_INTERVAL=10
readonly RUN_DIR=/run/hue-link

# ----------------------------------------------------------------------------
# Options
# ----------------------------------------------------------------------------
if bashio::config.has_value 'log_level'; then
    bashio::log.level "$(bashio::config 'log_level')"
fi

BRIDGE_IP="$(bashio::config 'bridge_ip')"
BRIDGE_MAC=""
if bashio::config.has_value 'bridge_mac'; then
    BRIDGE_MAC="$(bashio::config 'bridge_mac' | tr 'A-F-' 'a-f:')"
fi
WIFI_OPT="$(bashio::config 'wifi_interface' 'auto')"
ETH_OPT="$(bashio::config 'ethernet_interface' 'auto')"
MDNS_ENABLED="$(bashio::config 'mdns_reflector' 'true')"
DNS_OPT=()
if bashio::config.has_value 'dns_servers'; then
    while read -r d; do
        [[ -n "${d}" ]] && DNS_OPT+=("${d}")
    done < <(bashio::config 'dns_servers')
fi

# Runtime state
WIFI="" ETH="" ETH_MAC=""
PI_IP="" PREFIX="" NETMASK="" GATEWAY="" DNS_LIST=""
IPT="" FW_CHAIN=""
PROXY_MODE=""          # "sysctl" or "table"
APPLIED=false
NM_RELEASED=false
NM_FWD_ORIG=""
ARP_COUNTING=false
readonly ARP_TABLE=hue_wifi_bridge
DNSMASQ_PID="" AVAHI_PID=""
BRIDGE_UP=""
LAST_TRAFFIC="" TICKS=0

mkdir -p "${RUN_DIR}"

# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------
ip2int() {
    local a b c d
    IFS=. read -r a b c d <<< "$1"
    echo $(( (a << 24) | (b << 16) | (c << 8) | d ))
}

int2ip() {
    local i=$1
    echo "$(( (i >> 24) & 255 )).$(( (i >> 16) & 255 )).$(( (i >> 8) & 255 )).$(( i & 255 ))"
}

prefix2mask() {
    int2ip $(( (0xFFFFFFFF << (32 - $1)) & 0xFFFFFFFF ))
}

# same_subnet IP_A IP_B PREFIX
same_subnet() {
    local mask=$(( (0xFFFFFFFF << (32 - $3)) & 0xFFFFFFFF ))
    (( ( $(ip2int "$1") & mask ) == ( $(ip2int "$2") & mask ) ))
}

iface_exists() { [[ -n "$1" && -e "/sys/class/net/$1" ]]; }

detect_wifi() {
    local p
    for p in /sys/class/net/*; do
        if [[ -d "${p}/wireless" || -e "${p}/phy80211" ]]; then
            basename "${p}"
            return 0
        fi
    done
    return 1
}

detect_ethernet() {
    local n p
    # Home Assistant OS names the Pi 5's port end0; older images use eth0.
    for n in end0 eth0; do
        iface_exists "${n}" && { echo "${n}"; return 0; }
    done
    for p in /sys/class/net/*; do
        n="$(basename "${p}")"
        [[ -d "${p}/wireless" || -e "${p}/phy80211" ]] && continue
        [[ -e "${p}/device" ]] || continue            # skip virtual interfaces
        [[ "$(cat "${p}/type" 2>/dev/null)" == "1" ]] || continue
        echo "${n}"
        return 0
    done
    return 1
}

resolve_interfaces() {
    if [[ "${WIFI_OPT}" == "auto" ]]; then
        WIFI="$(detect_wifi)" || bashio::exit.nok "No Wi-Fi interface found. Set wifi_interface manually."
    else
        WIFI="${WIFI_OPT}"
    fi
    if [[ "${ETH_OPT}" == "auto" ]]; then
        ETH="$(detect_ethernet)" || bashio::exit.nok "No Ethernet interface found. Set ethernet_interface manually."
    else
        ETH="${ETH_OPT}"
    fi
    iface_exists "${WIFI}" || bashio::exit.nok "Wi-Fi interface '${WIFI}' does not exist."
    iface_exists "${ETH}" || bashio::exit.nok "Ethernet interface '${ETH}' does not exist."
    [[ "${WIFI}" != "${ETH}" ]] || bashio::exit.nok "Wi-Fi and Ethernet interface are both '${WIFI}'."
    ETH_MAC="$(cat "/sys/class/net/${ETH}/address")"
    bashio::log.info "Wi-Fi: ${WIFI}   Ethernet: ${ETH} (${ETH_MAC})"
}

# Home Assistant OS's NetworkManager owns the Ethernet port and keeps
# deleting addresses it didn't add. Ask it to leave the port alone while the
# add-on runs, and hand it back on stop.
nm_release_ethernet() {
    if ! command -v nmcli >/dev/null 2>&1 \
        || ! nmcli -t -f RUNNING general >/dev/null 2>&1; then
        bashio::log.warning "Can't reach NetworkManager. In Settings > System > Network, set ${ETH} IPv4 and IPv6 to Disabled."
        return 0
    fi
    if [[ "$(nmcli -g GENERAL.STATE device show "${ETH}" 2>/dev/null)" == *unmanaged* ]]; then
        bashio::log.info "NetworkManager is already leaving ${ETH} alone"
        return 0
    fi
    if nmcli device set "${ETH}" managed no; then
        NM_RELEASED=true
        bashio::log.info "Told NetworkManager to leave ${ETH} alone while the add-on runs"
        sleep 2
    else
        bashio::log.warning "NetworkManager refused to release ${ETH}. In Settings > System > Network, set ${ETH} IPv4 and IPv6 to Disabled."
    fi
}

nm_restore_ethernet() {
    [[ "${NM_RELEASED}" == true ]] || return 0
    nmcli device set "${ETH}" managed yes \
        && bashio::log.info "Gave ${ETH} back to NetworkManager"
    NM_RELEASED=false
}

# Prints "ADDR/PREFIX GATEWAY" for the Wi-Fi interface, or nothing.
read_wifi() {
    local cidr gw
    cidr="$(ip -4 -o addr show dev "${WIFI}" scope global 2>/dev/null | awk '{print $4; exit}')"
    [[ -n "${cidr}" ]] || return 1
    gw="$(ip -4 route show default dev "${WIFI}" 2>/dev/null | awk '/via/ {print $3; exit}')"
    [[ -n "${gw}" ]] || gw="$(ip -4 route show default 2>/dev/null | awk '/via/ {print $3; exit}')"
    [[ -n "${gw}" ]] || return 1
    echo "${cidr} ${gw}"
}

load_wifi_state() {
    local cidr
    read -r cidr GATEWAY <<< "$1"
    PI_IP="${cidr%/*}"
    PREFIX="${cidr#*/}"
    NETMASK="$(prefix2mask "${PREFIX}")"
    if (( ${#DNS_OPT[@]} > 0 )); then
        DNS_LIST="$(IFS=,; echo "${DNS_OPT[*]}")"
    else
        DNS_LIST="${GATEWAY}"
    fi
}

validate() {
    same_subnet "${BRIDGE_IP}" "${PI_IP}" "${PREFIX}" \
        || bashio::exit.nok "bridge_ip ${BRIDGE_IP} is not in the Wi-Fi subnet ${PI_IP}/${PREFIX}."
    [[ "${BRIDGE_IP}" != "${PI_IP}" ]] || bashio::exit.nok "bridge_ip is the Pi's own Wi-Fi address."
    [[ "${BRIDGE_IP}" != "${GATEWAY}" ]] || bashio::exit.nok "bridge_ip is your router's address."
    local net bcast host
    net=$(( $(ip2int "${PI_IP}") & $(ip2int "${NETMASK}") ))
    bcast=$(( net | (~$(ip2int "${NETMASK}") & 0xFFFFFFFF) ))
    host=$(ip2int "${BRIDGE_IP}")
    (( host != net && host != bcast )) \
        || bashio::exit.nok "bridge_ip ${BRIDGE_IP} is the network or broadcast address."
}

fwd_value() { cat "/proc/sys/net/ipv4/conf/$1/forwarding" 2>/dev/null || echo "?"; }

# NetworkManager 1.52+ can switch forwarding off per interface. Ask it to
# turn forwarding on for Wi-Fi, for the running connection only (the saved
# connection isn't changed); nm_restore_wifi_forwarding puts it back.
nm_enable_wifi_forwarding() {
    command -v nmcli >/dev/null 2>&1 || return 1
    local conn orig
    conn="$(nmcli -g GENERAL.CONNECTION device show "${WIFI}" 2>/dev/null)"
    [[ -n "${conn}" ]] || return 1
    orig="$(nmcli -g ipv4.forwarding connection show "${conn}" 2>/dev/null)"
    [[ -n "${orig}" ]] || return 1          # older NetworkManager: no such setting
    nmcli device modify "${WIFI}" ipv4.forwarding yes >/dev/null 2>&1 || return 1
    NM_FWD_ORIG="${orig}"
    sleep 1
}

nm_restore_wifi_forwarding() {
    [[ -n "${NM_FWD_ORIG}" ]] || return 0
    nmcli device modify "${WIFI}" ipv4.forwarding "${NM_FWD_ORIG}" >/dev/null 2>&1 \
        && bashio::log.info "Set ${WIFI} forwarding back to '${NM_FWD_ORIG}' in NetworkManager"
    NM_FWD_ORIG=""
}

# Forwarding has to be on for the Wi-Fi interface too: without it Linux
# neither answers ARP for the bridge on Wi-Fi nor routes traffic to it.
check_forwarding() {
    if [[ "$(cat /proc/sys/net/ipv4/ip_forward)" != "1" ]]; then
        { echo 1 > /proc/sys/net/ipv4/ip_forward; } 2>/dev/null \
            || bashio::exit.nok "IPv4 forwarding is off on the host and can't be enabled."
    fi
    local f
    for f in "${WIFI}" "${ETH}"; do
        [[ "$(fwd_value "${f}")" == "1" ]] && continue
        { echo 1 > "/proc/sys/net/ipv4/conf/${f}/forwarding"; } 2>/dev/null && continue
        if [[ "${f}" == "${WIFI}" ]] && nm_enable_wifi_forwarding \
            && [[ "$(fwd_value "${f}")" == "1" ]]; then
            bashio::log.info "Turned on forwarding for ${f} through NetworkManager (it was '${NM_FWD_ORIG}')"
            continue
        fi
        bashio::log.error "Forwarding is off on ${f} and the add-on can't turn it on, so traffic to the Hue Bridge can't get through."
    done
    bashio::log.info "Forwarding: all=$(cat /proc/sys/net/ipv4/conf/all/forwarding) ${WIFI}=$(fwd_value "${WIFI}") ${ETH}=$(fwd_value "${ETH}")"
}

# ----------------------------------------------------------------------------
# ARP counters: how many lookups for bridge_ip arrive on Wi-Fi, and how many
# the Pi answers. Diagnostic only; nothing is filtered.
# ----------------------------------------------------------------------------
arp_count_start() {
    command -v nft >/dev/null 2>&1 || return 0
    nft delete table arp "${ARP_TABLE}" 2>/dev/null
    if nft -f - 2>/dev/null <<EOF
table arp ${ARP_TABLE} {
    chain in {
        type filter hook input priority 0; policy accept;
        iifname "${WIFI}" arp operation request arp daddr ip ${BRIDGE_IP} counter
    }
    chain out {
        type filter hook output priority 0; policy accept;
        oifname "${WIFI}" arp operation reply arp saddr ip ${BRIDGE_IP} counter
    }
}
EOF
    then
        ARP_COUNTING=true
    else
        bashio::log.info "Can't count ARP on this host; skipping that check"
    fi
}

arp_count_stop() {
    [[ "${ARP_COUNTING}" == true ]] || return 0
    nft delete table arp "${ARP_TABLE}" 2>/dev/null
    ARP_COUNTING=false
}

# Prints "LOOKUPS ANSWERED".
arp_counts() {
    local c n req=0 rep=0
    for c in in out; do
        n="$(nft list chain arp "${ARP_TABLE}" "${c}" 2>/dev/null \
            | grep -o 'packets [0-9]*' | awk '{ s += $2 } END { print s + 0 }')"
        if [[ "${c}" == in ]]; then req="${n:-0}"; else rep="${n:-0}"; fi
    done
    echo "${req} ${rep}"
}

# ----------------------------------------------------------------------------
# Firewall: Docker sets the FORWARD policy to DROP, so allow our two flows.
# ----------------------------------------------------------------------------
pick_firewall() {
    local c
    for c in iptables-nft iptables-legacy; do
        if "${c}" -w -t filter -S DOCKER-USER >/dev/null 2>&1; then
            IPT="${c}" FW_CHAIN="DOCKER-USER"
            bashio::log.info "Firewall: ${IPT}, chain ${FW_CHAIN}"
            return
        fi
    done
    for c in iptables-nft iptables-legacy; do
        if "${c}" -w -t filter -S FORWARD 2>/dev/null | grep -q -e 'DOCKER' -e '-P FORWARD DROP'; then
            IPT="${c}" FW_CHAIN="FORWARD"
            bashio::log.info "Firewall: ${IPT}, chain ${FW_CHAIN}"
            return
        fi
    done
    IPT="iptables" FW_CHAIN="FORWARD"
    bashio::log.info "Firewall: no Docker chain found; using ${IPT} ${FW_CHAIN}"
}

fw_rules() {
    echo "-i ${WIFI} -o ${ETH} -d ${BRIDGE_IP} -j ACCEPT"
    if [[ -n "${BRIDGE_MAC}" ]]; then
        # Only forward traffic that really comes from the Hue Bridge, even if
        # another device on the Ethernet port takes bridge_ip.
        echo "-i ${ETH} -o ${WIFI} -s ${BRIDGE_IP} -m mac --mac-source ${BRIDGE_MAC} -j ACCEPT"
    else
        echo "-i ${ETH} -o ${WIFI} -s ${BRIDGE_IP} -j ACCEPT"
    fi
}

fw_apply() {
    local r
    while read -r r; do
        # shellcheck disable=SC2086
        "${IPT}" -w -C "${FW_CHAIN}" ${r} 2>/dev/null \
            || "${IPT}" -w -I "${FW_CHAIN}" 1 ${r} \
            || bashio::log.warning "Could not add firewall rule: ${r}"
    done < <(fw_rules)
}

# Packet counts on our two forwarding rules: "TO_BRIDGE FROM_BRIDGE".
fw_counters() {
    "${IPT}" -w -L "${FW_CHAIN}" -v -n -x 2>/dev/null | awk \
        -v w="${WIFI}" -v e="${ETH}" -v b="${BRIDGE_IP}" '
        $3 == "ACCEPT" {
            for (i = 4; i < NF; i++) {
                if ($i == w && $(i+1) == e && $(i+3) == b) { to += $1; break }
                if ($i == e && $(i+1) == w && $(i+2) == b) { from += $1; break }
            }
        }
        END { printf "%d %d\n", to, from }'
}

# Every minute, log how much traffic passed each way, so a log shows where
# it stops: nothing from the bridge means it isn't sending; traffic from it
# but none back means your network can't find bridge_ip on Wi-Fi.
report_traffic() {
    local now to from req=0 rep=0 arp=""
    now="$(fw_counters)"
    if [[ "${ARP_COUNTING}" == true ]]; then
        read -r req rep <<< "$(arp_counts)"
        arp="; ARP on ${WIFI}: ${req} lookups for ${BRIDGE_IP}, ${rep} answered"
    fi
    [[ "${now} ${req} ${rep}" != "${LAST_TRAFFIC}" ]] || return 0
    LAST_TRAFFIC="${now} ${req} ${rep}"
    read -r to from <<< "${now}"
    bashio::log.info "Traffic since start: ${from} packets from the Hue Bridge to the network, ${to} packets back to it${arp}"
    (( from > 0 && to == 0 )) || return 0
    if [[ "${ARP_COUNTING}" != true ]]; then
        bashio::log.warning "Nothing is coming back to ${BRIDGE_IP} from Wi-Fi: the router and other devices can't find it."
    elif (( req == 0 )); then
        bashio::log.warning "The Pi isn't receiving any lookups (ARP) for ${BRIDGE_IP} on Wi-Fi. The access point or the Pi's Wi-Fi chip is filtering them out."
    elif (( rep == 0 )); then
        bashio::log.warning "The Pi receives lookups for ${BRIDGE_IP} on Wi-Fi but isn't answering them (forwarding on ${WIFI}: $(fwd_value "${WIFI}"))."
    else
        bashio::log.warning "The Pi answers lookups for ${BRIDGE_IP}, but traffic for it still isn't arriving. The access point may be dropping the answers or the traffic."
    fi
}

fw_remove() {
    [[ -n "${IPT}" ]] || return 0
    local r
    while read -r r; do
        # shellcheck disable=SC2086
        while "${IPT}" -w -D "${FW_CHAIN}" ${r} 2>/dev/null; do :; done
    done < <(fw_rules)
}

# ----------------------------------------------------------------------------
# Proxy ARP
# ----------------------------------------------------------------------------
eth_proxy_sysctl=""

choose_proxy_mode() {
    eth_proxy_sysctl="/proc/sys/net/ipv4/conf/${ETH}/proxy_arp"
    if { echo 1 > "${eth_proxy_sysctl}"; } 2>/dev/null; then
        PROXY_MODE="sysctl"
    else
        # /proc/sys is read-only in the container. Fall back to one proxy
        # neighbour entry per LAN address, which only needs NET_ADMIN.
        (( PREFIX >= 20 )) || bashio::exit.nok \
            "Wi-Fi subnet /${PREFIX} is too large for per-address proxy ARP (max /20)."
        PROXY_MODE="table"
    fi
    bashio::log.info "Ethernet proxy ARP: ${PROXY_MODE}"
}

# Every host address in the LAN except the bridge and the Pi.
lan_hosts() {
    local net bcast i skip1 skip2
    net=$(( $(ip2int "${PI_IP}") & $(ip2int "${NETMASK}") ))
    bcast=$(( net | (~$(ip2int "${NETMASK}") & 0xFFFFFFFF) ))
    skip1=$(ip2int "${BRIDGE_IP}")
    skip2=$(ip2int "${PI_IP}")
    for (( i = net + 1; i < bcast; i++ )); do
        (( i == skip1 || i == skip2 )) && continue
        int2ip "${i}"
    done
}

eth_proxy_apply() {
    if [[ "${PROXY_MODE}" == "sysctl" ]]; then
        [[ "$(cat "${eth_proxy_sysctl}")" == "1" ]] || echo 1 > "${eth_proxy_sysctl}"
    else
        ip neigh show proxy dev "${ETH}" 2>/dev/null | grep -qwF "${GATEWAY}" && return 0
        lan_hosts | sed "s/^/neigh add proxy /; s/\$/ dev ${ETH}/" | ip -force -batch - 2>/dev/null
    fi
}

eth_proxy_remove() {
    if [[ "${PROXY_MODE}" == "sysctl" ]]; then
        { echo 0 > "${eth_proxy_sysctl}"; } 2>/dev/null
    elif [[ "${PROXY_MODE}" == "table" ]]; then
        lan_hosts | sed "s/^/neigh del proxy /; s/\$/ dev ${ETH}/" | ip -force -batch - 2>/dev/null
    fi
    return 0
}

# ----------------------------------------------------------------------------
# Network plumbing (idempotent; called every CHECK_INTERVAL)
# ----------------------------------------------------------------------------
apply_network() {
    ip link show dev "${ETH}" | grep -q '[<,]UP[,>]' || ip link set dev "${ETH}" up

    # Give Ethernet the Pi's own LAN address with the LAN netmask but no
    # subnet route: dnsmasq needs it to pick its DHCP range, and the bridge
    # can reach the Pi (Home Assistant's Hue integration) directly.
    if ! ip -4 -o addr show dev "${ETH}" | grep -q " ${PI_IP}/${PREFIX} "; then
        [[ "${APPLIED}" == true ]] \
            && bashio::log.warning "Something removed ${PI_IP}/${PREFIX} from ${ETH}; re-adding"
        ip addr add "${PI_IP}/${PREFIX}" dev "${ETH}" noprefixroute \
            || bashio::log.warning "Could not add ${PI_IP}/${PREFIX} to ${ETH}"
    fi

    # No "src": a route tied to an address is deleted along with it.
    if ! ip -4 route show exact "${BRIDGE_IP}/32" dev "${ETH}" 2>/dev/null | grep -q .; then
        [[ "${APPLIED}" == true ]] \
            && bashio::log.warning "Route to ${BRIDGE_IP} via ${ETH} was missing; re-adding"
        ip route replace "${BRIDGE_IP}/32" dev "${ETH}" \
            || bashio::log.warning "Could not add route to ${BRIDGE_IP} via ${ETH}"
    fi

    if ! ip neigh show proxy dev "${WIFI}" 2>/dev/null | grep -qwF "${BRIDGE_IP}"; then
        ip neigh add proxy "${BRIDGE_IP}" dev "${WIFI}" \
            || bashio::log.warning "Could not add Wi-Fi proxy ARP for ${BRIDGE_IP}"
    fi

    # Answer proxied ARP immediately instead of after a random 0-800 ms.
    ip ntable change name arp_cache dev "${WIFI}" proxy_delay 0 2>/dev/null
    ip ntable change name arp_cache dev "${ETH}" proxy_delay 0 2>/dev/null

    # Pin bridge_ip to the Hue Bridge's MAC so traffic for it can't be
    # pulled to another device on the Ethernet port by answering ARP.
    if [[ -n "${BRIDGE_MAC}" ]] \
        && ! ip neigh show "${BRIDGE_IP}" dev "${ETH}" 2>/dev/null \
            | grep -qF "lladdr ${BRIDGE_MAC} PERMANENT"; then
        ip neigh replace "${BRIDGE_IP}" lladdr "${BRIDGE_MAC}" dev "${ETH}" nud permanent \
            || bashio::log.warning "Could not pin ${BRIDGE_IP} to ${BRIDGE_MAC} on ${ETH}"
    fi

    eth_proxy_apply
    fw_apply
    APPLIED=true
}

remove_network() {
    [[ "${APPLIED}" == true ]] || return 0
    bashio::log.info "Removing network configuration"
    fw_remove
    eth_proxy_remove
    arp_count_stop
    ip neigh del proxy "${BRIDGE_IP}" dev "${WIFI}" 2>/dev/null
    [[ -n "${BRIDGE_MAC}" ]] && ip neigh del "${BRIDGE_IP}" dev "${ETH}" 2>/dev/null
    ip route del "${BRIDGE_IP}/32" dev "${ETH}" 2>/dev/null
    ip addr del "${PI_IP}/${PREFIX}" dev "${ETH}" 2>/dev/null
    APPLIED=false
}

# ----------------------------------------------------------------------------
# Services
# ----------------------------------------------------------------------------
start_dnsmasq() {
    local conf="${RUN_DIR}/dnsmasq.conf"
    {
        echo "port=0"
        echo "interface=${ETH}"
        echo "bind-interfaces"
        echo "dhcp-authoritative"
        echo "dhcp-leasefile=${RUN_DIR}/dnsmasq.leases"
        echo "log-facility=-"
        echo "log-dhcp"
        echo "dhcp-option=option:router,${GATEWAY}"
        echo "dhcp-option=option:dns-server,${DNS_LIST}"
        # Never answer the Pi's own DHCP client on this port.
        echo "dhcp-host=${ETH_MAC},ignore"
        if [[ -n "${BRIDGE_MAC}" ]]; then
            echo "dhcp-range=${BRIDGE_IP},static,${NETMASK},1h"
            echo "dhcp-host=${BRIDGE_MAC},${BRIDGE_IP}"
        else
            echo "dhcp-range=${BRIDGE_IP},${BRIDGE_IP},${NETMASK},1h"
        fi
    } > "${conf}"
    rm -f "${RUN_DIR}/dnsmasq.leases"
    dnsmasq --keep-in-foreground --conf-file="${conf}" &
    DNSMASQ_PID=$!
    bashio::log.info "DHCP on ${ETH}: ${BRIDGE_IP}/${PREFIX}, gateway ${GATEWAY}, DNS ${DNS_LIST}"
}

start_avahi() {
    [[ "${MDNS_ENABLED}" == "true" ]] || return 0
    local conf="${RUN_DIR}/avahi-daemon.conf"
    cat > "${conf}" <<EOF
[server]
use-ipv4=yes
use-ipv6=no
allow-interfaces=${WIFI},${ETH}
enable-dbus=no
ratelimit-interval-usec=1000000
ratelimit-burst=1000

[wide-area]
enable-wide-area=no

[publish]
disable-publishing=yes
disable-user-service-publishing=yes
publish-addresses=no
publish-hinfo=no
publish-workstation=no
publish-domain=no

[reflector]
enable-reflector=yes
reflect-ipv=no

[rlimits]
EOF
    mkdir -p /run/avahi-daemon
    rm -f /run/avahi-daemon/pid
    avahi-daemon --file="${conf}" --no-drop-root --no-chroot --no-rlimits &
    AVAHI_PID=$!
    bashio::log.info "mDNS reflector running between ${WIFI} and ${ETH}"
}

stop_services() {
    local p
    for p in "${DNSMASQ_PID}" "${AVAHI_PID}"; do
        [[ -n "${p}" ]] && kill "${p}" 2>/dev/null
    done
    for p in "${DNSMASQ_PID}" "${AVAHI_PID}"; do
        [[ -n "${p}" ]] && wait "${p}" 2>/dev/null
    done
    DNSMASQ_PID="" AVAHI_PID=""
}

check_services() {
    if [[ -n "${DNSMASQ_PID}" ]] && ! kill -0 "${DNSMASQ_PID}" 2>/dev/null; then
        bashio::log.warning "dnsmasq exited; restarting"
        start_dnsmasq
    fi
    if [[ -n "${AVAHI_PID}" ]] && ! kill -0 "${AVAHI_PID}" 2>/dev/null; then
        bashio::log.warning "avahi-daemon exited; restarting"
        start_avahi
    fi
}

report_bridge() {
    local now
    if ping -c 1 -W 2 "${BRIDGE_IP}" >/dev/null 2>&1; then now=up; else now=down; fi
    [[ "${now}" == "${BRIDGE_UP}" ]] && return 0
    BRIDGE_UP="${now}"
    if [[ "${now}" == up ]]; then
        bashio::log.info "Hue Bridge is reachable at ${BRIDGE_IP}"
    else
        bashio::log.warning "Hue Bridge not answering at ${BRIDGE_IP} yet (plugged in to ${ETH}? powered on?)"
    fi
}

# ----------------------------------------------------------------------------
# Lifecycle
# ----------------------------------------------------------------------------
shutdown() {
    bashio::log.info "Stopping"
    stop_services
    remove_network
    nm_restore_wifi_forwarding
    nm_restore_ethernet
    exit 0
}

bring_up() {
    validate
    check_forwarding
    choose_proxy_mode
    apply_network
    arp_count_start
    start_dnsmasq
    start_avahi
    BRIDGE_UP=""
}

main() {
    bashio::log.info "Starting Hue Wi-Fi Bridge Link"
    resolve_interfaces
    pick_firewall

    local state=""
    until state="$(read_wifi)"; do
        bashio::log.info "Waiting for ${WIFI} to get an IPv4 address and default route..."
        sleep 10
    done
    load_wifi_state "${state}"
    bashio::log.info "Wi-Fi LAN: ${PI_IP}/${PREFIX}, router ${GATEWAY}; Hue Bridge will be ${BRIDGE_IP}"

    validate
    # Make sure nobody on Wi-Fi already uses bridge_ip (before we start
    # answering for it ourselves). Clear any entry left by a crash first.
    ip neigh del proxy "${BRIDGE_IP}" dev "${WIFI}" 2>/dev/null
    if ! arping -q -D -c 2 -w 3 -I "${WIFI}" "${BRIDGE_IP}" >/dev/null 2>&1; then
        bashio::exit.nok "Another device on the Wi-Fi network already uses ${BRIDGE_IP}. Pick a free address outside your router's DHCP pool."
    fi

    trap shutdown SIGTERM SIGINT
    nm_release_ethernet
    bring_up

    if [[ "$(ip -4 -o addr show dev "${ETH}" | grep -vc " ${PI_IP}/")" != "0" ]]; then
        bashio::log.warning "${ETH} has other IPv4 addresses. In Settings > System > Network, set ${ETH} IPv4 and IPv6 to Disabled."
    fi

    while true; do
        sleep "${CHECK_INTERVAL}" &
        wait $!

        if ! state="$(read_wifi)"; then
            bashio::log.warning "${WIFI} has no IPv4 address right now; waiting"
            continue
        fi
        local cidr gw
        read -r cidr gw <<< "${state}"
        if [[ "${cidr}" != "${PI_IP}/${PREFIX}" || "${gw}" != "${GATEWAY}" ]]; then
            bashio::log.info "Wi-Fi changed to ${cidr} via ${gw}; reconfiguring"
            stop_services
            remove_network
            load_wifi_state "${state}"
            bring_up
            continue
        fi

        if [[ "$(fwd_value "${WIFI}")" != "1" || "$(fwd_value "${ETH}")" != "1" ]]; then
            bashio::log.warning "Forwarding was switched off; turning it back on"
            check_forwarding
        fi
        apply_network
        check_services
        report_bridge
        TICKS=$(( TICKS + 1 ))
        (( TICKS % 6 )) || report_traffic
    done
}

main "$@"
