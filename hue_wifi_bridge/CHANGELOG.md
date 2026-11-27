# Changelog

## 1.4.0

- New `mode: nat`. The Hue Bridge shares the Pi's address: it gets a private
  address on the cable and reaches the internet through the Pi, the Hue
  ports (TCP 80/443, UDP 2100) on the Pi's address are forwarded to it, and
  it's announced over Bonjour at Home Assistant's host name. Works on Wi-Fi
  networks that block the ARP answers `proxy_arp` relies on.
- `bridge_ip` is now only required in `proxy_arp` mode.
- Warn in `nat` mode when another add-on already uses ports 80 or 443.

## 1.3.0

- Check forwarding on the Wi-Fi interface itself. Without it the Pi neither
  answers for the Hue Bridge on Wi-Fi nor routes traffic to it, so nothing
  comes back to the bridge. Where NetworkManager (1.52+) has switched it off,
  turn it on for the running connection and restore it on stop.
- Log forwarding for each interface at startup, and fix it if it gets
  switched off while running.
- Count ARP lookups for the bridge's address arriving on Wi-Fi and how many
  the Pi answers, and say which step fails when nothing comes back.

## 1.2.1

- Log, once a minute when it changes, how many packets the add-on forwarded
  from the Hue Bridge to the network and back, and warn when traffic leaves
  the bridge but nothing comes back.

## 1.2.0

- Fix the Hue Bridge getting no internet: NetworkManager kept deleting the
  address on the Ethernet port, which also removed the route to the bridge.
  The add-on now tells NetworkManager to leave the port alone while it runs
  (needs `host_dbus`) and hands it back on stop.
- The route to the bridge no longer depends on that address, and the add-on
  checks every 10 seconds and logs when it has to repair something.
- Log the firewall and proxy ARP mode at startup.
- Drop avahi's default SSH service files, which only produced errors.

## 1.1.1

- Fix the add-on stopping silently right after startup. bashio turns on
  `errexit`, so the first harmless failed command ended the script.
- Stop logging "Read-only file system" errors on hosts where kernel settings
  can't be changed from the add-on.

## 1.1.0

- When `bridge_mac` is set, only forward traffic whose source MAC is the Hue
  Bridge's, and pin `bridge_ip` to that MAC on the Ethernet port, so another
  device can't take over the bridge's address.

## 1.0.0

- First release: proxy-ARP link between Wi-Fi and Ethernet, DHCP for the Hue
  Bridge, and an mDNS reflector for Hue app discovery.
