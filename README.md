# Hue Wi-Fi Bridge Link — Home Assistant add-on

A Home Assistant OS add-on for the Raspberry Pi 5 that puts a Philips Hue
Bridge plugged into the Pi's Ethernet port onto your Wi-Fi network.

## Install as a local add-on

1. Install the **Samba share** or **Advanced SSH & Web Terminal** add-on.
2. Copy the `hue_wifi_bridge` folder into the `addons` share, so you have
   `/addons/hue_wifi_bridge/config.yaml`.
3. *Settings → Add-ons → Add-on store → ⋮ → Check for updates.*
4. Open **Hue Wi-Fi Bridge Link** under *Local add-ons* and install it. It
   builds on the Pi, which takes a minute or two.
5. Follow the add-on's **Documentation** tab.

## Install from a Git repository

Add `https://github.com/thelectrowizard/hue-wifi-bridge-addon` in *Settings → Add-ons
→ Add-on store → ⋮ → Repositories*.
