# Hue Wi-Fi Bridge Link

Plug a Philips Hue Bridge into your Raspberry Pi 5's Ethernet port while the
Pi itself is on Wi-Fi. The add-on connects the Hue Bridge to your Wi-Fi
network, so:

- the Hue Bridge gets internet (firmware updates, remote control, Alexa/Google),
- phones and tablets on your network find it in the Hue app,
- Home Assistant's Hue integration can talk to it.

## Choosing a mode

| | `proxy_arp` (default) | `nat` |
| --- | --- | --- |
| Bridge's address on your network | Its own, `bridge_ip` | Shares the Pi's |
| Works on any Wi-Fi network | No: needs the Wi-Fi network to pass ARP for the bridge's address to the Pi | Yes |
| Hue app discovery | Bonjour and Hue's cloud | Bonjour (Hue's cloud reports an address phones can't reach) |
| Uses ports 80 and 443 on the Pi | No | Yes |
| Apple Home through the bridge | Works | Not supported yet |

Start with `proxy_arp`. If the log warns that nothing is coming back to the
bridge from Wi-Fi (some access points, including UniFi, and Wi-Fi chips
filter what it relies on), switch to `nat`.

## How it works

### `proxy_arp`

A Wi-Fi client can't be bridged at layer 2, so the add-on builds a
**proxy-ARP pseudo-bridge**:

1. A small DHCP server on the Ethernet port hands the Hue Bridge
   `bridge_ip` — an address from your Wi-Fi subnet — with your real router as
   its gateway.
2. The Pi answers ARP on Wi-Fi for `bridge_ip`, answers ARP on Ethernet for the
   rest of the LAN, and routes packets between the two.
3. An mDNS reflector repeats the bridge's Bonjour announcements onto Wi-Fi so
   the Hue app discovers it.

To everything else on your network the Hue Bridge is just another device at
`bridge_ip`.

### `nat`

1. The Hue Bridge gets the private address `10.254.42.2` on the cable, and
   reaches the internet through the Pi, the way devices sit behind a home
   router.
2. Connections to the Pi's address on TCP 80 and 443 (Hue app and API) and
   UDP 2100 (Hue Sync and entertainment areas) are forwarded to the bridge.
   Home Assistant keeps port 8123.
3. The add-on announces the bridge over Bonjour at Home Assistant's host name
   (for example `homeassistant.local`), so the Hue app finds it at the Pi's
   address.

Your network only ever needs to reach the Pi's own address, so this works
wherever Home Assistant itself is reachable.

## Setup

1. **Pick a mode** (see above). For `proxy_arp`, also pick an address for the
   Hue Bridge: in the same subnet as the Pi's Wi-Fi address and not used by
   anything else. Best: an address outside your router's DHCP pool (e.g.
   `192.168.1.250` if the pool is `.100–.200`), or add a DHCP reservation for
   it on your router.
2. **Leave Ethernet to the add-on.** While it runs, the add-on tells Home
   Assistant OS's NetworkManager to stop managing the Ethernet port (`end0` on
   a Pi 5), and hands it back when it stops. If the log says it can't reach
   NetworkManager, go to *Settings → System → Network*, open the Ethernet
   adapter, and set both **IPv4** and **IPv6** to **Disabled**. Keep Wi-Fi as
   your working connection.
3. **Configure the add-on** and start it.
4. **Plug the Hue Bridge into the Pi** (directly, or through a small switch)
   and power it on. Within a minute the log should say
   `Hue Bridge is reachable at …`.
5. Open the Hue app on your phone. It should find the bridge. If it doesn't,
   add it by IP: `bridge_ip` in `proxy_arp` mode, or the Pi's address in `nat`
   mode.

If the Hue Bridge was already set up on another network, it keeps its lights,
rooms, and scenes. It just has a new IP address.

## Options

| Option | Default | Description |
| --- | --- | --- |
| `mode` | `proxy_arp` | `proxy_arp` gives the bridge its own LAN address; `nat` has it share the Pi's. |
| `bridge_ip` | empty | `proxy_arp` mode: the LAN address the Hue Bridge will use. Required in that mode; ignored in `nat`. |
| `bridge_mac` | empty | The Hue Bridge's MAC address (on its label). When set, only that device gets an address from the add-on, only its traffic is forwarded to your network, and the Pi only sends the bridge's traffic to that MAC. Recommended. |
| `wifi_interface` | `auto` | Wi-Fi interface name (`wlan0` on a Pi 5). |
| `ethernet_interface` | `auto` | Ethernet interface name (`end0` on a Pi 5 with Home Assistant OS). |
| `dns_servers` | empty | DNS servers given to the Hue Bridge. Empty uses your router. |
| `mdns_reflector` | `true` | Bonjour for the Hue app: in `proxy_arp` mode, repeat the bridge's announcements onto Wi-Fi; in `nat` mode, announce the bridge at the Pi's address. |
| `log_level` | `info` | Add-on log verbosity. |

## Home Assistant's Hue integration

The Pi reaches the bridge directly over Ethernet. If the integration doesn't
discover it automatically, add it with *Settings → Devices & services → Add
integration → Philips Hue* and enter `bridge_ip` (`proxy_arp`) or
`10.254.42.2` (`nat`).

## Troubleshooting

- **"Nothing is coming back to … from Wi-Fi" / "isn't receiving any lookups"**
  — your Wi-Fi network or the Pi's Wi-Fi chip blocks what `proxy_arp` relies
  on. Switch to `mode: nat`.
- **"Another device on the Wi-Fi network already uses …"** — `bridge_ip` is
  taken. Pick another free address.
- **"bridge_ip … is not in the Wi-Fi subnet"** — use an address in the same
  range as the Pi's Wi-Fi address shown in the log.
- **"Forwarding is off on wlan0 and the add-on can't turn it on"** — traffic
  arriving on Wi-Fi can't reach the bridge in either mode. This needs a host
  setting the add-on can't change.
- **"Something on the Pi already listens on …:443"** (`nat`) — another add-on
  uses port 80 or 443. Connections from your network to those ports now reach
  the Hue Bridge instead. Move the other add-on to a different port, or use
  `proxy_arp`.
- **Bridge never becomes reachable** — check the cable and the bridge's
  network LED, then look for `DHCPOFFER`/`DHCPACK` lines in the log. If there
  are none, set `bridge_mac` and restart. A bridge with a *static* IP
  configured in the Hue app must be set back to DHCP.
- **Hue app can't find the bridge but it's reachable** — Hue's cloud discovery
  needs the bridge online for a minute or two. You can also open
  `http://<address>/` in a browser on your phone, using `bridge_ip` or the
  Pi's address in `nat` mode, to confirm it's reachable.
- **"Something removed … from end0; re-adding"** — something on the host is
  still managing the Ethernet port. Set it to Disabled as in setup step 2.
- **UniFi (or another system) doesn't list the Hue Bridge** — expected. The
  bridge's traffic reaches your network through the Pi, so it shows up as the
  Pi, if at all.
- **Pi's Wi-Fi address changed** — the add-on notices and reconfigures
  itself. Giving the Pi a DHCP reservation on your router avoids this.

## Limits

- IPv4 only. The Hue app and integration both work over IPv4.
- `nat` mode uses `10.254.42.0/24` for the cable to the bridge, so it can't
  run on a Wi-Fi network that uses those addresses.
- `nat` mode doesn't forward Apple Home (HomeKit) or Matter to the bridge.
- `proxy_arp` mode doesn't support Wi-Fi subnets larger than `/20` on hosts
  where the add-on can't enable kernel proxy ARP directly.
- With `bridge_mac` set, a device that copies both the Hue Bridge's IP and
  MAC address can still get through; MAC addresses can be spoofed. Other
  devices on the Ethernet port can't reach your network, but can still reach
  the Pi itself if they set an address by hand.
- Stopping the add-on removes everything it set up; the Hue Bridge goes
  offline until it's started again.
