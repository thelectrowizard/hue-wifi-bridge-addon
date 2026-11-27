# Changelog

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
