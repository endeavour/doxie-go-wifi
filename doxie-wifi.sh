# Configure a Doxie Go Wi-Fi (DX250) scanner to join a network.
#
# USB only exposes the scan volume (Apparent 2740:0006). The Wi-Fi settings
# live on the scanner's HTTP API (port 8080). By default the scanner is at
# 192.168.1.100 after you join its open "Doxie_XXXXXX" access point.
# This script will switch the host Wi-Fi to that AP, POST the network, then
# switch the host back so the scanner can be confirmed on the target LAN.
#
# Undocumented but used by the Doxie desktop app:
#   GET  /hello.json
#   GET  /networks.json
#   GET  /networks/available.json
#   POST /networks/test.json   {"ssid","security","password","IP_Mode":"DHCP"}
# A successful test is stored (up to 5 networks) and the scanner joins it.

set -euo pipefail

DX250_URL="http://192.168.1.100:8080"
SE_URL="http://10.10.100.1"
CURL_OPTS=(--silent --show-error --max-time 15 --connect-timeout 4)

usage() {
  cat <<'EOF'
Usage: doxie-wifi <command> [options]

Commands:
  status                 Show USB attachment and scanner status
  scan                   List networks the scanner can see
  networks               List networks saved on the scanner
  connect SSID           Join SSID (password via --password or DOXIE_WIFI_PASSWORD)

Options:
  --password PASS        Wi-Fi passphrase (or DOXIE_WIFI_PASSWORD)
  --security TYPE        Override security, e.g. "WPA2 Personal AES"
                         Default: value reported by the scanner, else that string
  --scanner-password P   HTTP basic auth password (username is always "doxie")
  --host URL             API base URL (skip discovery)
  --iface IFACE          Wi-Fi interface for joining the Doxie AP (default: first NM wifi device)
  --no-switch            Do not change the host's Wi-Fi connection
  -h, --help

Examples:
  nix run . -- status
  nix run . -- connect fernie --password 'hunter2'
EOF
}

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

need() { command -v "$1" >/dev/null 2>&1 || die "missing '$1' (run via nix run / nix develop)"; }

usb_doxie() {
  if command -v lsusb >/dev/null 2>&1; then
    lsusb -d 2740:0006 2>/dev/null || true
  fi
}

curl_auth() {
  if [[ -n "${SCANNER_PASSWORD:-}" ]]; then
    CURL_AUTH=(-u "doxie:${SCANNER_PASSWORD}")
  else
    CURL_AUTH=()
  fi
}

curl_api() {
  local method="$1" url="$2"
  shift 2
  curl_auth
  curl "${CURL_OPTS[@]}" -X "$method" "${CURL_AUTH[@]}" "$@" "$url"
}

probe_url() {
  local url="$1" code
  curl_auth
  code=$(curl "${CURL_OPTS[@]}" --output /tmp/doxie-hello.json --write-out '%{http_code}' \
    "${CURL_AUTH[@]}" \
    "${url}/hello.json" || true)
  if [[ "$code" == "200" ]] && jq -e .model /tmp/doxie-hello.json >/dev/null 2>&1; then
    printf '%s' "$url"
    return 0
  fi
  return 1
}

ssdp_find() {
  python3 - <<'PY'
import socket, time
msg = (
    "M-SEARCH * HTTP/1.1\r\n"
    "HOST: 239.255.255.250:1900\r\n"
    "MAN: \"ssdp:discover\"\r\n"
    "MX: 2\r\n"
    "ST: ssdp:all\r\n"
    "\r\n"
).encode()
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM, socket.IPPROTO_UDP)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.settimeout(0.4)
try:
    s.bind(("", 0))
    s.sendto(msg, ("239.255.255.250", 1900))
    end = time.time() + 3
    seen = set()
    while time.time() < end:
        try:
            data, _ = s.recvfrom(8192)
        except socket.timeout:
            continue
        text = data.decode("latin1", "replace")
        if "doxie" not in text.lower() and "DX250" not in text and "DX255" not in text and "DX300" not in text:
            continue
        loc = ""
        server = ""
        for line in text.splitlines():
            if line.lower().startswith("location:"):
                loc = line.split(":", 1)[1].strip()
            elif line.lower().startswith("server:") or line.lower().startswith("usn:"):
                server += " " + line
        key = loc or text[:80]
        if key in seen:
            continue
        seen.add(key)
        print(loc)
        print(server.strip())
except OSError:
    pass
PY
}

wifi_iface() {
  if [[ -n "${IFACE:-}" ]]; then
    printf '%s' "$IFACE"
    return
  fi
  nmcli -t -f DEVICE,TYPE device status 2>/dev/null \
    | awk -F: '$2=="wifi" && $1 !~ /^p2p/ {print $1; exit}'
}

doxie_ssids() {
  local iface="$1"
  nmcli -t -f SSID,SIGNAL,SECURITY device wifi list ${iface:+ifname "$iface"} --rescan yes 2>/dev/null \
    | awk -F: '$1 ~ /^Doxie_/ {print}'
}

switch_to_ap() {
  local iface="$1" ssid="$2"
  PREV_WIFI=$(nmcli -t -f NAME,TYPE,DEVICE connection show --active \
    | awk -F: -v dev="$iface" '$2=="802-11-wireless" && $3==dev {print $1; exit}')
  echo "Joining scanner access point ${ssid} on ${iface}..." >&2
  nmcli device wifi connect "$ssid" ifname "$iface" || die "could not join ${ssid} (is NetworkManager allowed to control ${iface}?) "
  # DHCP on the Doxie AP can take a few seconds.
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    if probe_url "$DX250_URL" >/dev/null; then
      return 0
    fi
    sleep 1
  done
  die "joined ${ssid} but ${DX250_URL}/hello.json did not respond"
}

restore_wifi() {
  local iface="$1" target_ssid="$2" target_pass="$3"
  [[ "${SWITCHED:-0}" == "1" ]] || return 0
  echo "Reconnecting host Wi-Fi to ${target_ssid}..."
  if ! nmcli device wifi connect "$target_ssid" password "$target_pass" ifname "$iface"; then
    if [[ -n "${PREV_WIFI:-}" ]]; then
      echo "Could not join ${target_ssid}; restoring ${PREV_WIFI}" >&2
      nmcli connection up "$PREV_WIFI" ifname "$iface" || true
    fi
    return 1
  fi
}

discover() {
  local found=""
  if [[ -n "${HOST_URL:-}" ]]; then
    probe_url "$HOST_URL" && return 0
    die "scanner did not respond at ${HOST_URL}/hello.json"
  fi
  if found=$(probe_url "$DX250_URL"); then
    printf '%s' "$found"
    return 0
  fi
  if found=$(probe_url "$SE_URL"); then
    printf '%s' "$found"
    return 0
  fi
  local loc
  loc=$(ssdp_find | awk 'NR==1 && $0 ~ /^http/ {print; exit}')
  if [[ -n "$loc" ]]; then
    # LOCATION is often http://ip:port/ or http://ip:port/hello.json
    loc=${loc%/hello.json}
    loc=${loc%/}
    if probe_url "$loc"; then
      printf '%s' "$loc"
      return 0
    fi
  fi
  if [[ "${NO_SWITCH:-0}" == "1" ]]; then
    return 1
  fi
  local iface ssid_line ssid
  iface=$(wifi_iface || true)
  [[ -n "$iface" ]] || return 1
  command -v nmcli >/dev/null 2>&1 || return 1
  echo "Scanner API not reachable; scanning for a Doxie access point on ${iface}..." >&2
  ssid_line=$(doxie_ssids "$iface" | head -n 1 || true)
  [[ -n "$ssid_line" ]] || return 1
  ssid=${ssid_line%%:*}
  local count
  count=$(doxie_ssids "$iface" | wc -l)
  if [[ "$count" -gt 1 ]]; then
    echo "Multiple Doxie access points:" >&2
    doxie_ssids "$iface" >&2
    die "pass --host after joining the right Doxie_ network, or power off the extras"
  fi
  switch_to_ap "$iface" "$ssid"
  SWITCHED=1
  SWITCH_IFACE=$iface
  printf '%s' "$DX250_URL"
}

require_base() {
  BASE=$(discover) || die "could not find a Doxie. Turn Wi-Fi on (tap the back button; light should go solid blue), then re-run. USB attachment alone is not enough."
  echo "Scanner at ${BASE}" >&2
  jq . /tmp/doxie-hello.json
  MODEL=$(jq -r .model /tmp/doxie-hello.json)
  if [[ "$MODEL" != "DX250" ]]; then
    echo "warning: model ${MODEL} is not DX250. The desktop app configures Go SE / Q from a web page (/options-wifi.asp), not this JSON call. Trying anyway." >&2
  fi
}

cmd_status() {
  local usb
  usb=$(usb_doxie || true)
  if [[ -n "$usb" ]]; then
    echo "USB: ${usb}"
  else
    echo "USB: no Apparent Doxie (2740:0006) attached"
  fi
  if BASE=$(discover); then
    echo "API: ${BASE}"
    jq . /tmp/doxie-hello.json
    echo "Saved networks:"
    curl_api GET "${BASE}/networks.json" | jq . || true
  else
    echo "API: not reachable"
    echo "Turn the scanner Wi-Fi on, then re-run. Configuration is not done over the USB mass-storage interface."
    exit 1
  fi
}

cmd_scan() {
  require_base
  curl_api GET "${BASE}/networks/available.json" | jq .
}

cmd_networks() {
  require_base
  curl_api GET "${BASE}/networks.json" | jq .
}

pick_security() {
  local ssid="$1"
  if [[ -n "${SECURITY:-}" ]]; then
    printf '%s' "$SECURITY"
    return
  fi
  local avail
  avail=$(curl_api GET "${BASE}/networks/available.json" || true)
  local sec
  # The scanner sometimes returns security as a string and sometimes as
  # ["WPA2 Personal TKIP", "WPA2 Personal AES"]. Prefer AES.
  sec=$(printf '%s' "$avail" | jq -er --arg s "$ssid" '
    (if type=="array" then . else .networks? // . end)
    | map(select(.ssid == $s))
    | sort_by(-((.signal // "0") | tonumber))
    | .[0].security // empty
    | if type == "array" then
        (map(select(test("AES"))) | .[0]) // .[0] // empty
      else . end
  ' || true)
  if [[ -n "$sec" && "$sec" != "null" ]]; then
    printf '%s' "$sec"
    return
  fi
  echo "SSID not in the scanner's scan; assuming WPA2 Personal AES (pass --security to override)" >&2
  printf '%s' "WPA2 Personal AES"
}

cmd_connect() {
  local ssid="${1:-}"
  [[ -n "$ssid" ]] || die "connect requires an SSID"
  local pass="${PASSWORD:-${DOXIE_WIFI_PASSWORD:-}}"
  local ssid_len pass_len
  ssid_len=$(printf '%s' "$ssid" | wc -c)
  [[ "$ssid_len" -le 32 ]] || die "SSID must be at most 32 bytes"
  require_base
  local security
  security=$(pick_security "$ssid")
  if [[ -z "$pass" ]]; then
    if [[ -n "$security" ]]; then
      die "this network looks protected (${security}); pass --password or set DOXIE_WIFI_PASSWORD"
    fi
  else
    pass_len=$(printf '%s' "$pass" | wc -c)
    # DX250 firmware rejects ';' and passphrases over 50 characters.
    [[ "$pass" != *";"* ]] || die "Doxie Go Wi-Fi cannot join a network whose password contains a semicolon"
    if [[ "$MODEL" == "DX250" && "$pass_len" -gt 50 ]]; then
      die "Doxie Go Wi-Fi passwords must be 50 characters or fewer (got ${pass_len})"
    fi
    if [[ "$pass_len" -gt 60 ]]; then
      die "password must be 60 characters or fewer"
    fi
  fi

  local body
  body=$(jq -n --arg ssid "$ssid" --arg security "$security" --arg password "$pass" \
    '{ssid: $ssid, security: $security, password: $password, IP_Mode: "DHCP"}')
  echo "Saving and testing network:"
  printf '%s\n' "$body" | jq 'if .password != "" then .password = "***" else . end'

  local code
  curl_auth
  code=$(curl "${CURL_OPTS[@]}" --output /tmp/doxie-join.json --write-out '%{http_code}' \
    -X POST -H 'Content-Type: application/json' \
    "${CURL_AUTH[@]}" \
    --data "$body" \
    "${BASE}/networks/test.json" || true)
  echo "POST /networks/test.json -> HTTP ${code}"
  if [[ -s /tmp/doxie-join.json ]]; then
    jq . /tmp/doxie-join.json 2>/dev/null || cat /tmp/doxie-join.json
    echo
  fi
  [[ "$code" == 2* ]] || die "scanner rejected the network (HTTP ${code})"

  echo "Scanner is restarting its Wi-Fi and joining ${ssid} (about 45 seconds)..."
  if [[ "${SWITCHED:-0}" == "1" ]]; then
    restore_wifi "$SWITCH_IFACE" "$ssid" "$pass" || die "scanner was configured, but this host did not rejoin ${ssid}"
  fi

  local i hello
  for i in $(seq 1 24); do
    sleep 5
    if hello=$(ssdp_find | awk 'NR==1 {print; exit}') && [[ -n "$hello" ]]; then
      hello=${hello%/hello.json}
      hello=${hello%/}
      if url=$(probe_url "$hello") && jq -e --arg s "$ssid" '.mode=="Client" and .network==$s' /tmp/doxie-hello.json >/dev/null; then
        echo "Connected at ${url}:"
        jq . /tmp/doxie-hello.json
        return 0
      fi
    fi
    # Already on the target LAN: the scanner may answer at a known client IP from the last hello.
    if [[ -n "${BASE}" ]] && url=$(probe_url "$BASE") && jq -e --arg s "$ssid" '.mode=="Client" and .network==$s' /tmp/doxie-hello.json >/dev/null; then
      echo "Connected at ${url}:"
      jq . /tmp/doxie-hello.json
      return 0
    fi
    printf '  still waiting (%ss)\n' "$((i * 5))"
  done
  echo "Network was accepted, but the scanner did not confirm it joined ${ssid} within 2 minutes." >&2
  echo "It may still be associating. Check the blue light (solid = ready) and re-run: doxie-wifi status" >&2
  exit 1
}

HOST_URL=""
PASSWORD="${DOXIE_WIFI_PASSWORD:-}"
SECURITY=""
SCANNER_PASSWORD="${DOXIE_SCANNER_PASSWORD:-}"
IFACE=""
NO_SWITCH=0
SWITCHED=0
SWITCH_IFACE=""
BASE=""
MODEL=""

args=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --password) PASSWORD="${2:-}"; shift 2 ;;
    --security) SECURITY="${2:-}"; shift 2 ;;
    --scanner-password) SCANNER_PASSWORD="${2:-}"; shift 2 ;;
    --host) HOST_URL="${2:-}"; shift 2 ;;
    --iface) IFACE="${2:-}"; shift 2 ;;
    --no-switch) NO_SWITCH=1; shift ;;
    --) shift; args+=("$@"); break ;;
    -*) die "unknown option: $1" ;;
    *) args+=("$1"); shift ;;
  esac
done

cmd="${args[0]:-}"
[[ -n "$cmd" ]] || { usage; exit 1; }
need curl
need jq

case "$cmd" in
  status) cmd_status ;;
  scan) cmd_scan ;;
  networks) cmd_networks ;;
  connect) cmd_connect "${args[1]:-}" ;;
  *) die "unknown command: $cmd" ;;
esac
