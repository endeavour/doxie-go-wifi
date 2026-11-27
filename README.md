# Doxie Go Wi-Fi setup

Join a Doxie Go Wi-Fi (DX250) to a 2.4 GHz network from Linux. Dependencies come from `flake.nix`.

USB is only the scan volume (`Apparent 2740:0006`, label `DOXIE`). Wi-Fi settings are not on that volume. They are on the scanner's HTTP API, port 8080, which the Doxie desktop app also uses.

## Use

Turn the scanner on and tap the Wi-Fi button. Flashing blue and green means Wi-Fi is starting. Solid blue means the open `Doxie_XXXXXX` access point is up.

```bash
nix run . -- status
nix run . -- scan
nix run . -- connect 'network-name' --password 'wifi-password'
```

`connect` joins the scanner's access point if needed, posts the network, then waits until the scanner reports it has joined. This machine's wired connection is left alone. If this machine was using Wi-Fi, the script switches it back to the target network afterward.

Passwords cannot contain `;` and must be 50 characters or fewer. If an API password was set in the Doxie app, pass it with `--scanner-password` (username is always `doxie`).

Other flags: `--security`, `--host`, `--iface`, `--no-switch`. The password can also be set in `DOXIE_WIFI_PASSWORD`.

## What the scanner will accept

This unit is firmware Wi-Fi 1.29, the last firmware for the DX250. The radio is 802.11b/g/n on 2.4 GHz only. A shared 2.4/5 GHz name is fine only if the 2.4 GHz access point is plain WPA2-PSK AES.

`POST /networks/test.json` returns HTTP 202 as soon as the test starts. That is not confirmation that the password worked or that the join succeeded. A failed test is not saved, and the scanner goes back to its own access point.

