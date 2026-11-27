# Hue Wi-Fi Bridge Link

Plug a Philips Hue Bridge into your Raspberry Pi 5's Ethernet port while the
Pi itself is on Wi-Fi. The add-on puts the Hue Bridge on your Wi-Fi network
with its own normal LAN address, so:

- the Hue Bridge gets internet (firmware updates, remote control, Alexa/Google),
- phones and tablets on your network find it in the Hue app as usual,
- Home Assistant's Hue integration can talk to it.

## How it works

A Wi-Fi client can't be bridged at layer 2, so the add-on builds a
**proxy-ARP pseudo-bridge**:

1. A small DHCP server on the Ethernet port hands the Hue Bridge
   `bridge_ip` — an address from your Wi-Fi subnet — with your real router as
   its gateway.
2. The Pi answers ARP on Wi-Fi for `bridge_ip`, answers ARP on Ethernet for the
   rest of the LAN, and routes packets between the two.
3. An mDNS reflector repeats the bridge's Bonjour announcements onto Wi-Fi so
   the Hue app discovers it.

There's no NAT and no port forwarding. To everything else on your network the
Hue Bridge is just another device at `bridge_ip`.

## Setup

1. **Pick an address for the Hue Bridge.** It must be in the same subnet as
   the Pi's Wi-Fi address and not used by anything else. Best: an address
   outside your router's DHCP pool (e.g. `192.168.1.250` if the pool is
   `.100–.200`). If you can't change the pool, add a DHCP reservation for it on
   your router so the router never hands it to another device.
2. **Leave Ethernet to the add-on.** While it runs, the add-on tells Home
   Assistant OS's NetworkManager to stop managing the Ethernet port (`end0` on
   a Pi 5), and hands it back when it stops. If the log says it can't reach
   NetworkManager, go to *Settings → System → Network*, open the Ethernet
   adapter, and set both **IPv4** and **IPv6** to **Disabled**. Keep Wi-Fi as
   your working connection.
3. **Configure the add-on.** Set `bridge_ip`, then start it.
4. **Plug the Hue Bridge into the Pi** (directly, or through a small switch)
   and power it on. Within a minute the log should say
   `Hue Bridge is reachable at …`.
5. Open the Hue app on your phone. It finds the bridge like any other.

If the Hue Bridge was already set up on another network, it keeps its lights,
rooms, and scenes. It just has a new IP address.

## Options

| Option | Default | Description |
| --- | --- | --- |
| `bridge_ip` | *(required)* | LAN address the Hue Bridge will use. |
| `bridge_mac` | empty | The Hue Bridge's MAC address (on its label). When set, only that device is given `bridge_ip`, only its traffic is forwarded to your network, and the Pi only sends traffic for `bridge_ip` to that MAC. Recommended. |
| `wifi_interface` | `auto` | Wi-Fi interface name (`wlan0` on a Pi 5). |
| `ethernet_interface` | `auto` | Ethernet interface name (`end0` on a Pi 5 with Home Assistant OS). |
| `dns_servers` | empty | DNS servers given to the Hue Bridge. Empty uses your router. |
| `mdns_reflector` | `true` | Repeat mDNS/Bonjour between Wi-Fi and Ethernet so the Hue app can discover the bridge. |
| `log_level` | `info` | Add-on log verbosity. |

## Home Assistant's Hue integration

The Pi reaches the bridge directly over Ethernet. If the integration doesn't
discover it automatically, add it with *Settings → Devices & services → Add
integration → Philips Hue* and enter `bridge_ip`.

## Troubleshooting

- **"Another device on the Wi-Fi network already uses …"** — `bridge_ip` is
  taken. Pick another free address.
- **"bridge_ip … is not in the Wi-Fi subnet"** — use an address in the same
  range as the Pi's Wi-Fi address shown in the log.
- **Bridge never becomes reachable** — check the cable and the bridge's
  network LED, then look for `DHCPOFFER`/`DHCPACK` lines in the log. If there
  are none, set `bridge_mac` and restart. A bridge with a *static* IP
  configured in the Hue app must be set back to DHCP (or to `bridge_ip`).
- **Hue app can't find the bridge but it's reachable** — the app also uses
  Hue's cloud discovery, which needs the bridge online for a minute or two.
  You can also open `http://<bridge_ip>/` in a browser on your phone to
  confirm it's reachable.
- **"Something removed … from end0; re-adding"** — something on the host is
  still managing the Ethernet port. Set it to Disabled as in setup step 2.
- **UniFi (or another system) doesn't list the Hue Bridge** — expected. The
  bridge's traffic reaches your network through the Pi, so it shows up as the
  Pi, if at all.
- **Pi's Wi-Fi address changed** — the add-on notices and reconfigures
  itself. Giving the Pi a DHCP reservation on your router avoids this.

## Limits

- IPv4 only. The Hue app and integration both work over IPv4.
- Wi-Fi subnets larger than `/20` aren't supported on hosts where the add-on
  can't enable kernel proxy ARP directly.
- With `bridge_mac` set, a device that copies both the Hue Bridge's IP and
  MAC address can still get through; MAC addresses can be spoofed. Other
  devices on the Ethernet port can't reach your network, but can still reach
  the Pi itself if they set an address by hand.
- Stopping the add-on removes everything it set up; the Hue Bridge goes
  offline until it's started again.
