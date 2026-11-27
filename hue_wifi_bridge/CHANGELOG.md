# Changelog

## 1.1.0

- When `bridge_mac` is set, only forward traffic whose source MAC is the Hue
  Bridge's, and pin `bridge_ip` to that MAC on the Ethernet port, so another
  device can't take over the bridge's address.

## 1.0.0

- First release: proxy-ARP link between Wi-Fi and Ethernet, DHCP for the Hue
  Bridge, and an mDNS reflector for Hue app discovery.
