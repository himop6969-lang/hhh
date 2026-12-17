#!/usr/bin/env bash
sudo cp app/honeygain_file/libhg.so.1.0.0 /usr/lib/
sudo cp app/honeygain_file/libhg.so.2.0.0 /usr/lib/
sudo cp app/honeygain_file/libmsquic.so.2 /usr/lib/
set -euo pipefail

PROXY_FILE="${1:-proxies.txt}"
HONEYGAIN_BIN="${HONEYGAIN_BIN:-./app/honeygain_file/honeygain}"
HONEYGAIN_ACCOUNTS_FILE="${HONEYGAIN_ACCOUNTS_FILE:-./honeygain_password.txt}"
CHECK_WORKING="${CHECK_WORKING:-1}"
CHECK_SPEED="${CHECK_SPEED:-0}"
MAX_LAT_MS="${MAX_LAT_MS:-1500}"
CONNECT_TIMEOUT="${CONNECT_TIMEOUT:-5}"
TOTAL_TIMEOUT="${TOTAL_TIMEOUT:-12}"
FORCE_NS_DNS="${FORCE_NS_DNS:-1}"
NS_DNS_LIST="${NS_DNS_LIST:-1.1.1.1 8.8.8.8}"
BASE_NS="${BASE_NS:-honeyns}"
VETH_PREFIX="${VETH_PREFIX:-honey}"
WORKDIR="${WORKDIR:-/tmp/honeygain_multi}"
FWMARK="${FWMARK:-0x22b}"
TUN_TABLE="${TUN_TABLE:-100}"
BYPASS_UDP53="${BYPASS_UDP53:-1}"
BYPASS_ALL_UDP="${BYPASS_ALL_UDP:-0}"
DEVICES_PER_ACCOUNT="${DEVICES_PER_ACCOUNT:-10}"
STAGGER_DELAY="${STAGGER_DELAY:-0.5}"

# ── Supervisor / auto-heal tuning ───────────────────────────────────────────
# HEALTH_CHECK_INTERVAL: how often (seconds) the supervisor checks every slot.
#   Cheap by design: a dead/alive check is a `kill -0` syscall per slot (no
#   fork, no ps table scan) — logs are only read for a slot that just died.
HEALTH_CHECK_INTERVAL="${HEALTH_CHECK_INTERVAL:-30}"
# Backoff schedule for a slot that keeps crashing: 10s, 20s, 40s, 80s, 160s,
# capped at MAX_BACKOFF. Prevents a dying proxy/process from eating CPU in a
# tight restart loop.
MAX_BACKOFF="${MAX_BACKOFF:-300}"
# After this many restart attempts, stop retrying and mark the slot dead —
# a chronically-crashing slot is probably a bad proxy, not a blip.
MAX_RESTARTS_BEFORE_DEAD="${MAX_RESTARTS_BEFORE_DEAD:-8}"
# Log rotation: once a per-slot log passes LOG_MAX_BYTES, truncate it down to
# its last LOG_KEEP_BYTES so months of uptime don't fill the disk.
LOG_MAX_BYTES="${LOG_MAX_BYTES:-2000000}"
LOG_KEEP_BYTES="${LOG_KEEP_BYTES:-200000}"

mkdir -p "$WORKDIR"
STATUS_FILE="$WORKDIR/status.json"

declare -a HONEYGAIN_ACCOUNTS=()
declare -a ACTIVE_SLOTS=()
declare -A SLOT_PROXY=() SLOT_EMAIL=() SLOT_PASSWORD=() SLOT_DEVICE_NUM=()
declare -A SLOT_RESTARTS=() SLOT_NEXT_RETRY=() SLOT_DEAD=() SLOT_LAST_STATE=()

require_root() {
  if [[ $EUID -ne 0 ]]; then
    echo "Run as root. Example: sudo $0 $PROXY_FILE"
    exit 1
  fi
  command -v tun2socks >/dev/null 2>&1 || { echo "tun2socks not found in PATH"; exit 1; }
  [[ -x "$HONEYGAIN_BIN" ]] || { echo "Honeygain binary not executable: $HONEYGAIN_BIN"; exit 1; }
  [[ -f "$HONEYGAIN_ACCOUNTS_FILE" ]] || { echo "Honeygain account file not found: $HONEYGAIN_ACCOUNTS_FILE"; exit 1; }
}

load_honeygain_accounts() {
  while IFS='|' read -r email password; do
    [[ -n "${email:-}" && -n "${password:-}" ]] || continue
    HONEYGAIN_ACCOUNTS+=("$email|$password")
  done < "$HONEYGAIN_ACCOUNTS_FILE"

  (( ${#HONEYGAIN_ACCOUNTS[@]} > 0 )) || {
    echo "No Honeygain accounts configured in $HONEYGAIN_ACCOUNTS_FILE"
    exit 1
  }
}

calc_octets() {
  local idx="$1"
  local B=$(( (idx-1) / 254 + 1 ))
  local C=$(( (idx-1) % 254 + 1 ))
  echo "$B" "$C"
}

parse_proxy() {
  local line="$1"
  local proto rest creds hostport user pass host port
  proto="${line%%://*}"
  rest="${line#*://}"
  creds="${rest%@*}"
  hostport="${rest#*@}"
  user="${creds%%:*}"
  pass="${creds#*:}"
  host="${hostport%%:*}"
  port="${hostport#*:}"

  case "$proto" in
    socks5|socks5h|http|https) ;;
    *) echo "UNSUPPORTED_PROTO"; return 1 ;;
  esac

  echo "$proto" "$user" "$pass" "$host" "$port"
}

check_proxy() {
  local proxy="$1"
  local start end ms
  local p="$proxy"
  if [[ "$p" == socks5://* ]]; then
    p="socks5h://${p#socks5://}"
  fi

  start="$(date +%s%3N)"
  if ! curl -fsS --proxy "$p" --connect-timeout "$CONNECT_TIMEOUT" --max-time "$TOTAL_TIMEOUT" "http://1.1.1.1" >/dev/null; then
    echo "FAIL"
    return 1
  fi

  end="$(date +%s%3N)"
  ms=$(( end - start ))
  if [[ "$CHECK_SPEED" == "1" ]] && (( ms > MAX_LAT_MS )); then
    echo "SLOW ${ms}ms"
    return 2
  fi

  echo "OK ${ms}ms"
}

setup_nat_once() {
  sysctl -w net.ipv4.ip_forward=1 >/dev/null
  if ! iptables -t nat -C POSTROUTING -s 10.0.0.0/8 -j MASQUERADE 2>/dev/null; then
    iptables -t nat -A POSTROUTING -s 10.0.0.0/8 -j MASQUERADE
  fi
  if ! iptables -C FORWARD -s 10.0.0.0/8 -j ACCEPT 2>/dev/null; then
    iptables -A FORWARD -s 10.0.0.0/8 -j ACCEPT
  fi
  if ! iptables -C FORWARD -d 10.0.0.0/8 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null; then
    iptables -A FORWARD -d 10.0.0.0/8 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
  fi
}

create_ns_with_veth() {
  local idx="$1"
  local ns="${BASE_NS}${idx}"
  local veth_host="${VETH_PREFIX}${idx}h"
  local veth_ns="${VETH_PREFIX}${idx}n"
  local B C
  read -r B C <<<"$(calc_octets "$idx")"

  ip netns add "$ns" 2>/dev/null || true
  if ! ip link show "$veth_host" >/dev/null 2>&1; then
    ip link add "$veth_host" type veth peer name "$veth_ns"
  fi
  ip link set "$veth_ns" netns "$ns"
  ip addr add "10.${B}.${C}.1/24" dev "$veth_host" 2>/dev/null || true
  ip link set "$veth_host" up
  ip netns exec "$ns" ip addr add "10.${B}.${C}.2/24" dev "$veth_ns" 2>/dev/null || true
  ip netns exec "$ns" ip link set lo up
  ip netns exec "$ns" ip link set "$veth_ns" up
  ip netns exec "$ns" ip route replace default via "10.${B}.${C}.1" dev "$veth_ns"

  if [[ "$FORCE_NS_DNS" == "1" ]]; then
    mkdir -p "/etc/netns/$ns"
    : > "/etc/netns/$ns/resolv.conf"
    for d in $NS_DNS_LIST; do
      echo "nameserver $d" >> "/etc/netns/$ns/resolv.conf"
    done
  fi

  echo "$ns"
}

pin_proxy_route_in_ns() {
  local ns="$1"
  local idx="$2"
  local proxy_host="$3"
  local B C
  read -r B C <<<"$(calc_octets "$idx")"
  local gw="10.${B}.${C}.1"
  local dev="${VETH_PREFIX}${idx}n"

  if [[ "$proxy_host" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    ip netns exec "$ns" ip route replace "$proxy_host/32" via "$gw" dev "$dev" || true
  else
    mapfile -t ips < <(getent ahostsv4 "$proxy_host" | awk '{print $1}' | sort -u)
    for ip in "${ips[@]}"; do
      ip netns exec "$ns" ip route replace "$ip/32" via "$gw" dev "$dev" || true
    done
  fi
}

bypass_dns_via_veth() {
  local ns="$1"
  local idx="$2"
  local B C
  read -r B C <<<"$(calc_octets "$idx")"
  local gw="10.${B}.${C}.1"
  local dev="${VETH_PREFIX}${idx}n"
  local resolv="/etc/netns/$ns/resolv.conf"

  if [[ -f "$resolv" ]]; then
    while read -r _ ip; do
      [[ "${_:-}" == "nameserver" ]] || continue
      [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
      ip netns exec "$ns" ip route replace "$ip/32" via "$gw" dev "$dev" || true
    done < <(grep -E '^\s*nameserver\s+' "$resolv")
  else
    for ip in 1.1.1.1 8.8.8.8; do
      ip netns exec "$ns" ip route replace "$ip/32" via "$gw" dev "$dev" || true
    done
  fi
}

reset_ns_firewall_allow_all() {
  local ns="$1"
  ip netns exec "$ns" sh -c '
    iptables -F
    iptables -t nat -F
    iptables -t mangle -F
    iptables -t raw -F 2>/dev/null || true
    iptables -P INPUT ACCEPT
    iptables -P OUTPUT ACCEPT
    iptables -P FORWARD ACCEPT
  '
}

configure_policy_routing() {
  local ns="$1"
  local idx="$2"
  local B C
  read -r B C <<<"$(calc_octets "$idx")"
  local gw="10.${B}.${C}.1"
  local dev="${VETH_PREFIX}${idx}n"

  ip netns exec "$ns" ip route replace default via "$gw" dev "$dev" 2>/dev/null || true
  ip netns exec "$ns" ip route flush table "$TUN_TABLE" 2>/dev/null || true
  ip netns exec "$ns" ip route add default dev tun0 table "$TUN_TABLE" 2>/dev/null || true
  ip netns exec "$ns" ip rule add fwmark "$FWMARK" lookup main priority 100 2>/dev/null || true
  if [[ "$BYPASS_ALL_UDP" == "1" ]]; then
    ip netns exec "$ns" ip rule add ipproto udp lookup main priority 101 2>/dev/null || true
  elif [[ "$BYPASS_UDP53" == "1" ]]; then
    ip netns exec "$ns" ip rule add ipproto udp dport 53 lookup main priority 101 2>/dev/null || true
    ip netns exec "$ns" ip rule add iif lo ipproto udp dport 53 lookup main priority 102 2>/dev/null || true
  fi
  ip netns exec "$ns" ip rule add lookup "$TUN_TABLE" priority 200 2>/dev/null || true
}

email_mailname() {
  local email="$1"
  local localpart="${email%@*}"
  local sanitized
  sanitized="$(printf '%s' "$localpart" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9._-]/-/g')"
  printf '%s' "${sanitized:-device}"
}

start_tun2socks_and_honeygain() {
  local idx="$1"
  local proxy="$2"
  local email="$3"
  local password="$4"
  local device_num="$5"

  local parsed proto user pass host port
  parsed="$(parse_proxy "$proxy")" || { echo "[$idx] Bad proxy: $proxy"; return 1; }
  read -r proto user pass host port <<<"$parsed"

  local ns
  ns="$(create_ns_with_veth "$idx")"

  local B C
  read -r B C <<<"$(calc_octets "$idx")"

  ip netns exec "$ns" ip tuntap add dev tun0 mode tun
  ip netns exec "$ns" ip addr add "198.18.${B}.${C}/30" dev tun0
  ip netns exec "$ns" ip link set tun0 up

  pin_proxy_route_in_ns "$ns" "$idx" "$host"

  local t_pidfile="$WORKDIR/tun2socks_${idx}.pid"
  local t_logfile="$WORKDIR/tun2socks_${idx}.log"
  ip netns exec "$ns" bash -c "
    tun2socks -device tun0 -proxy '$proxy' -fwmark '$FWMARK' >'$t_logfile' 2>&1 &
    echo \$! > '$t_pidfile'
  "

  configure_policy_routing "$ns" "$idx"
  bypass_dns_via_veth "$ns" "$idx"
  reset_ns_firewall_allow_all "$ns"

  local inst_dir="$WORKDIR/inst_${idx}"
  local mailname
  mailname="$(email_mailname "$email")"
  local device_name="${mailname}-${device_num}"
  local app_logfile="$WORKDIR/honeygain_${idx}.log"
  mkdir -p "$inst_dir"

  echo "[$idx] Starting Honeygain for $email as device=$device_name via proxy=$proxy (netns=$ns)"
  ip netns exec "$ns" bash -c "cd '$(pwd)'; export HOME='$inst_dir'; '$HONEYGAIN_BIN' -tou-accept -email '$email' -pass '$password' -device '$device_name'" \
    >"$app_logfile" 2>&1 &

  echo $! >"$WORKDIR/honeygain_${idx}.pid"
}

# ── Supervisor: restart helpers ─────────────────────────────────────────────
# Re-launches just the Honeygain binary inside an already-existing netns —
# used when the tunnel (tun2socks) is still fine and only the app died.
restart_honeygain_slot() {
  local idx="$1"
  local ns="${BASE_NS}${idx}"
  local email="${SLOT_EMAIL[$idx]}"
  local password="${SLOT_PASSWORD[$idx]}"
  local device_num="${SLOT_DEVICE_NUM[$idx]}"
  local inst_dir="$WORKDIR/inst_${idx}"
  local mailname device_name app_logfile
  mailname="$(email_mailname "$email")"
  device_name="${mailname}-${device_num}"
  app_logfile="$WORKDIR/honeygain_${idx}.log"

  echo "[$idx] (restart #$(( ${SLOT_RESTARTS[$idx]:-0} ))) relaunching Honeygain for $email device=$device_name" >>"$app_logfile"
  ip netns exec "$ns" bash -c "cd '$(pwd)'; export HOME='$inst_dir'; '$HONEYGAIN_BIN' -tou-accept -email '$email' -pass '$password' -device '$device_name'" \
    >>"$app_logfile" 2>&1 &
  echo $! >"$WORKDIR/honeygain_${idx}.pid"
}

# Rebuilds the tunnel (tun2socks + policy routing) for a slot whose tunnel
# died — then the caller restarts Honeygain on top of it.
restart_tunnel_slot() {
  local idx="$1"
  local ns="${BASE_NS}${idx}"
  local proxy="${SLOT_PROXY[$idx]}"
  local parsed proto user pass host port
  parsed="$(parse_proxy "$proxy")" || { echo "[$idx] Bad proxy on restart: $proxy"; return 1; }
  read -r proto user pass host port <<<"$parsed"

  local t_pidfile="$WORKDIR/tun2socks_${idx}.pid"
  local t_logfile="$WORKDIR/tun2socks_${idx}.log"
  pin_proxy_route_in_ns "$ns" "$idx" "$host"
  ip netns exec "$ns" bash -c "
    tun2socks -device tun0 -proxy '$proxy' -fwmark '$FWMARK' >>'$t_logfile' 2>&1 &
    echo \$! > '$t_pidfile'
  "
  configure_policy_routing "$ns" "$idx"
}

is_alive() {
  local pid="$1"
  [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null
}

# Looks only at the two connection-state markers that matter for triage:
# the most recent of "connected and running" vs "not_valid_login_credentials"
# tells us whether a dead process is worth restarting at all.
last_connection_state() {
  local logfile="$1"
  grep -E "Honeygain service is connected and running|not_valid_login_credentials" "$logfile" 2>/dev/null | tail -1
}

backoff_seconds() {
  local n="$1"
  local s=$(( 10 * (1 << (n - 1)) ))
  (( s > MAX_BACKOFF )) && s="$MAX_BACKOFF"
  echo "$s"
}

rotate_log_if_big() {
  local file="$1"
  [[ -f "$file" ]] || return 0
  local size
  size="$(stat -c%s "$file" 2>/dev/null || echo 0)"
  if (( size > LOG_MAX_BYTES )); then
    tail -c "$LOG_KEEP_BYTES" "$file" > "${file}.tmp" 2>/dev/null && mv "${file}.tmp" "$file"
  fi
}

# One pass over every slot. Steady-state cost is just two `kill -0` syscalls
# per slot (tunnel pid + app pid) — log files are only opened for a slot that
# is actually down, so the cost of this loop scales with failures, not with
# fleet size.
supervisor_tick() {
  local idx now hpid tpid tunnel_alive app_alive logfile state restarts delay next_retry
  now="$(date +%s)"

  for idx in "${ACTIVE_SLOTS[@]}"; do
    [[ "${SLOT_DEAD[$idx]:-0}" == "1" ]] && continue

    hpid="$(cat "$WORKDIR/honeygain_${idx}.pid" 2>/dev/null || true)"
    tpid="$(cat "$WORKDIR/tun2socks_${idx}.pid" 2>/dev/null || true)"

    tunnel_alive=0; app_alive=0
    is_alive "$tpid" && tunnel_alive=1
    is_alive "$hpid" && app_alive=1

    (( tunnel_alive == 1 && app_alive == 1 )) && continue

    logfile="$WORKDIR/honeygain_${idx}.log"
    state="$(last_connection_state "$logfile")"

    if [[ "$state" == *"not_valid_login_credentials"* ]]; then
      SLOT_DEAD[$idx]=1
      SLOT_LAST_STATE[$idx]="login_dead"
      echo "[$idx] marking DEAD — Honeygain rejected the login, will not retry (fix the account's credentials to bring it back)" >>"$logfile"
      continue
    fi

    next_retry="${SLOT_NEXT_RETRY[$idx]:-0}"
    (( now < next_retry )) && continue

    restarts=$(( ${SLOT_RESTARTS[$idx]:-0} + 1 ))
    if (( restarts > MAX_RESTARTS_BEFORE_DEAD )); then
      SLOT_DEAD[$idx]=1
      SLOT_LAST_STATE[$idx]="restart_exhausted"
      echo "[$idx] marking DEAD — $restarts restart attempts all failed (likely a bad proxy)" >>"$logfile"
      continue
    fi
    SLOT_RESTARTS[$idx]="$restarts"
    delay="$(backoff_seconds "$restarts")"
    SLOT_NEXT_RETRY[$idx]=$(( now + delay ))

    if (( tunnel_alive == 0 )); then
      echo "[$idx] tunnel is down — rebuilding tunnel + Honeygain (attempt $restarts, next retry backoff ${delay}s if this fails again)" >>"$logfile"
      restart_tunnel_slot "$idx" || true
      sleep 1
      restart_honeygain_slot "$idx"
    else
      echo "[$idx] Honeygain process died — restarting (attempt $restarts, next retry backoff ${delay}s if this fails again)" >>"$logfile"
      restart_honeygain_slot "$idx"
    fi
    SLOT_LAST_STATE[$idx]="restarted"
  done
}

write_status() {
  local tmp="${STATUS_FILE}.tmp"
  local idx hpid alive dead mailname first=1
  {
    printf '{\n  "updated_at": %d,\n  "slots": [\n' "$(date +%s)"
    for idx in "${ACTIVE_SLOTS[@]}"; do
      [[ $first -eq 1 ]] || printf ',\n'
      first=0
      hpid="$(cat "$WORKDIR/honeygain_${idx}.pid" 2>/dev/null || true)"
      alive=false; is_alive "$hpid" && alive=true
      dead=false; [[ "${SLOT_DEAD[$idx]:-0}" == "1" ]] && dead=true
      mailname="$(email_mailname "${SLOT_EMAIL[$idx]}")"
      printf '    {"slot": %s, "email": "%s", "device": "%s-%s", "pid_alive": %s, "dead": %s, "restarts": %s, "last_state": "%s"}' \
        "$idx" "${SLOT_EMAIL[$idx]}" "$mailname" "${SLOT_DEVICE_NUM[$idx]}" \
        "$alive" "$dead" "${SLOT_RESTARTS[$idx]:-0}" "${SLOT_LAST_STATE[$idx]:-started}"
    done
    printf '\n  ]\n}\n'
  } > "$tmp" && mv "$tmp" "$STATUS_FILE"
}

cleanup() {
  echo
  echo "Cleaning up Honeygain namespaces..."
  for f in "$WORKDIR"/honeygain_*.pid; do [[ -f "$f" ]] && kill "$(cat "$f")" 2>/dev/null || true; done
  for f in "$WORKDIR"/tun2socks_*.pid; do [[ -f "$f" ]] && kill "$(cat "$f")" 2>/dev/null || true; done
  for ns in $(ip netns list | awk '{print $1}' | grep -E "^${BASE_NS}[0-9]+$" || true); do
    local idx="${ns#${BASE_NS}}"
    ip link del "${VETH_PREFIX}${idx}h" 2>/dev/null || true
    ip netns del "$ns" 2>/dev/null || true
    rm -rf "/etc/netns/$ns" 2>/dev/null || true
  done
}

RUNNING_COUNT=0
confirm_cleanup() {
  echo
  echo "!!! Ctrl+C pressed !!!"
  local confirm_answer=""
  read -rp "Type 'yes' to stop all ${RUNNING_COUNT} running instance(s), or press Enter to keep running: " confirm_answer < /dev/tty
  if [[ "$confirm_answer" == "yes" ]]; then
    cleanup
    exit 0
  else
    echo "Cancelled - still running. (Ctrl+C again if you want to stop.)"
  fi
}

trap confirm_cleanup INT
trap cleanup TERM EXIT

main() {
  require_root
  load_honeygain_accounts
  setup_nat_once
  [[ -f "$PROXY_FILE" ]] || { echo "Proxy file not found: $PROXY_FILE"; exit 1; }

  mapfile -t proxies < <(grep -vE '^\s*$|^\s*#' "$PROXY_FILE" | tr -d '\r')
  (( ${#proxies[@]} > 0 )) || { echo "No proxies in $PROXY_FILE"; exit 1; }

  local max_devices=$(( ${#HONEYGAIN_ACCOUNTS[@]} * DEVICES_PER_ACCOUNT ))
  echo "Loaded ${#proxies[@]} proxies from $PROXY_FILE"
  echo "Loaded ${#HONEYGAIN_ACCOUNTS[@]} Honeygain account(s); capacity=${max_devices} devices"
  echo "Stagger delay between each instance start=${STAGGER_DELAY}s"

  local used=0
  local i=0
  local proxy res account_idx device_num email password account_entry
  for proxy in "${proxies[@]}"; do
    i=$((i+1))

    if (( used >= max_devices )); then
      echo "Reached Honeygain capacity (${max_devices} devices across ${#HONEYGAIN_ACCOUNTS[@]} account(s)). Remaining proxies are skipped."
      break
    fi

    if [[ "$CHECK_WORKING" == "1" ]]; then
      res="$(check_proxy "$proxy" || true)"
      if [[ "$res" == FAIL* ]]; then
        echo "[src#$i] dead: $proxy"
        continue
      fi
      if [[ "$res" == SLOW* ]]; then
        echo "[src#$i] too slow ($res): $proxy"
        continue
      fi
      echo "[src#$i] ok ($res): $proxy"
    fi

    used=$((used+1))
    account_idx=$(( (used - 1) / DEVICES_PER_ACCOUNT ))
    device_num=$(( (used - 1) % DEVICES_PER_ACCOUNT + 1 ))
    account_entry="${HONEYGAIN_ACCOUNTS[$account_idx]}"
    email="${account_entry%%|*}"
    password="${account_entry#*|}"

    start_tun2socks_and_honeygain "$used" "$proxy" "$email" "$password" "$device_num" || {
      echo "[$used] Failed to start instance for proxy: $proxy - skipping"
      continue
    }

    ACTIVE_SLOTS+=("$used")
    SLOT_PROXY[$used]="$proxy"
    SLOT_EMAIL[$used]="$email"
    SLOT_PASSWORD[$used]="$password"
    SLOT_DEVICE_NUM[$used]="$device_num"
    SLOT_RESTARTS[$used]=0
    SLOT_NEXT_RETRY[$used]=0
    SLOT_DEAD[$used]=0
    SLOT_LAST_STATE[$used]="started"

    sleep "$STAGGER_DELAY"
  done

  (( used > 0 )) || { echo "No usable proxies after filtering."; exit 1; }

  RUNNING_COUNT="$used"

  echo
  echo "Started $used Honeygain device(s). Logs:"
  echo "  $WORKDIR/honeygain_*.log"
  echo "  $WORKDIR/tun2socks_*.log"
  echo "Supervisor active — health checks every ${HEALTH_CHECK_INTERVAL}s, status written to $STATUS_FILE"
  echo "Ctrl+C to stop (you'll be asked to confirm before anything is stopped)."

  while true; do
    supervisor_tick
    for idx in "${ACTIVE_SLOTS[@]}"; do
      rotate_log_if_big "$WORKDIR/honeygain_${idx}.log"
      rotate_log_if_big "$WORKDIR/tun2socks_${idx}.log"
    done
    write_status
    sleep "$HEALTH_CHECK_INTERVAL"
  done
}

main "$@"
