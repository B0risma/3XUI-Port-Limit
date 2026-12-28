#!/usr/bin/env bash
set -Eeuo pipefail

PROGRAM="3xui-port-limit"
INSTALL_PATH="/usr/local/sbin/${PROGRAM}"
CONFIG_PATH="/etc/${PROGRAM}.conf"
IFACE_PATH="/etc/${PROGRAM}.interface"
UNIT_PATH="/etc/systemd/system/${PROGRAM}.service"
FILTER_PREF_IP="49152"
FILTER_PREF_IPV6="49153"
DEFAULT_BURST="256k"

die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

info() {
  printf '%s\n' "$*"
}

require_root() {
  [ "$(id -u)" -eq 0 ] || die "Please run as root"
}

validate_port() {
  case "${1:-}" in
    ''|*[!0-9]*) die "Port must be an integer between 1 and 65535" ;;
  esac
  [ "$1" -ge 1 ] && [ "$1" -le 65535 ] || die "Port must be an integer between 1 and 65535"
}

normalize_rate() {
  local rate="${1:-}"
  if [[ "$rate" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    rate="${rate}mbit"
  fi
  [[ "$rate" =~ ^[0-9]+([.][0-9]+)?(kbit|mbit|gbit)$ ]] || \
    die "Invalid bandwidth format; examples: 500kbit, 10mbit, 1gbit; plain numbers are treated as mbit"
  printf '%s\n' "$rate"
}

detect_iface() {
  local iface=""
  if [ -s "$IFACE_PATH" ]; then
    read -r iface < "$IFACE_PATH"
  fi
  if [ -z "$iface" ]; then
    iface="$(ip -o route show default 2>/dev/null | awk '{print $5; exit}')"
  fi
  if [ -z "$iface" ]; then
    iface="$(ip -o -6 route show default 2>/dev/null | awk '{print $5; exit}')"
  fi
  [ -n "$iface" ] || die "Unable to detect public network interface, please run: ${PROGRAM} set-iface eth0"
  [ -e "/sys/class/net/$iface" ] || die "Interface does not exist: $iface"
  printf '%s\n' "$iface"
}

ensure_tc() {
  command -v tc >/dev/null 2>&1 || die "tc is missing, please run first: apt-get update && apt-get install -y iproute2"
}

ensure_clsact() {
  local iface="$1"
  if ! tc qdisc show dev "$iface" | grep -qw clsact; then
    tc qdisc add dev "$iface" clsact
  fi
}

clear_filters() {
  local iface="$1" direction
  for direction in ingress egress; do
    tc filter del dev "$iface" "$direction" protocol ip pref "$FILTER_PREF_IP" 2>/dev/null || true
    tc filter del dev "$iface" "$direction" protocol ipv6 pref "$FILTER_PREF_IPV6" 2>/dev/null || true
  done
}

filter_pref_for_family() {
  case "$1" in
    ip) printf '%s\n' "$FILTER_PREF_IP" ;;
    ipv6) printf '%s\n' "$FILTER_PREF_IPV6" ;;
    *) die "Unsupported protocol family: $1" ;;
  esac
}

add_filter_new_policer() {
  local iface="$1" direction="$2" family="$3" l4proto="$4" port_field="$5" port="$6" rate="$7" index="$8" pref
  pref="$(filter_pref_for_family "$family")"
  tc filter add dev "$iface" "$direction" protocol "$family" pref "$pref" \
    flower ip_proto "$l4proto" "$port_field" "$port" skip_hw \
    action police rate "$rate" burst "$DEFAULT_BURST" conform-exceed drop/ok index "$index"
}

add_filter_shared_policer() {
  local iface="$1" direction="$2" family="$3" l4proto="$4" port_field="$5" port="$6" index="$7" pref
  pref="$(filter_pref_for_family "$family")"
  tc filter add dev "$iface" "$direction" protocol "$family" pref "$pref" \
    flower ip_proto "$l4proto" "$port_field" "$port" skip_hw \
    action police index "$index"
}

police_indexes() {
  local port="$1"
  # Use fixed indexes in the reserved range so TCP/UDP and IPv4/IPv6 for the same port share the token bucket.
  printf '%s %s\n' "$((1000000 + port * 2))" "$((1000001 + port * 2))"
}

delete_police_actions_for_port() {
  local port="$1" ingress_index egress_index
  read -r ingress_index egress_index < <(police_indexes "$port")
  tc actions delete action police index "$ingress_index" 2>/dev/null || true
  tc actions delete action police index "$egress_index" 2>/dev/null || true
}

delete_configured_police_actions() {
  local port rate extra
  [ -e "$CONFIG_PATH" ] || return 0
  while read -r port rate extra; do
    [ -n "${port:-}" ] || continue
    [[ "$port" == \#* ]] && continue
    delete_police_actions_for_port "$port"
  done < "$CONFIG_PATH"
}

apply_rules() {
  require_root
  ensure_tc
  local iface port rate extra count=0 ingress_index egress_index
  iface="$(detect_iface)"
  if [ ! -e "$CONFIG_PATH" ]; then
    install -m 600 /dev/null "$CONFIG_PATH"
  fi

  # Validate the full configuration first to avoid clearing currently working rules when there is a format error.
  while read -r port rate extra; do
    [ -n "${port:-}" ] || continue
    [[ "$port" == \#* ]] && continue
    [ -z "${extra:-}" ] || die "Invalid configuration line format: $port $rate $extra"
    validate_port "$port"
    normalize_rate "$rate" >/dev/null
  done < "$CONFIG_PATH"

  ensure_clsact "$iface"
  clear_filters "$iface"

  while read -r port rate extra; do
    [ -n "${port:-}" ] || continue
    [[ "$port" == \#* ]] && continue
    [ -z "${extra:-}" ] || die "Invalid configuration line format: $port $rate $extra"
    validate_port "$port"
    rate="$(normalize_rate "$rate")"

    read -r ingress_index egress_index < <(police_indexes "$port")
    tc actions delete action police index "$ingress_index" 2>/dev/null || true
    tc actions delete action police index "$egress_index" 2>/dev/null || true

    # Client -> 3x-ui: enters the public port; 3x-ui -> client: sent from the public port.
    # Each direction shares one policer, so the combined TCP+UDP and IPv4+IPv6 traffic will not exceed the configured rate.
    add_filter_new_policer    "$iface" ingress ip   tcp dst_port "$port" "$rate" "$ingress_index"
    add_filter_shared_policer "$iface" ingress ip   udp dst_port "$port" "$ingress_index"
    add_filter_shared_policer "$iface" ingress ipv6 tcp dst_port "$port" "$ingress_index"
    add_filter_shared_policer "$iface" ingress ipv6 udp dst_port "$port" "$ingress_index"

    add_filter_new_policer    "$iface" egress  ip   tcp src_port "$port" "$rate" "$egress_index"
    add_filter_shared_policer "$iface" egress  ip   udp src_port "$port" "$egress_index"
    add_filter_shared_policer "$iface" egress  ipv6 tcp src_port "$port" "$egress_index"
    add_filter_shared_policer "$iface" egress  ipv6 udp src_port "$port" "$egress_index"
    count=$((count + 1))
  done < "$CONFIG_PATH"

  info "Applied $count port rate limit rules; interface: $iface; TCP/UDP, IPv4/IPv6, and ingress/egress are rate-limited separately."
}

save_rule() {
  require_root
  local port="$1" rate="$2" tmp
  validate_port "$port"
  rate="$(normalize_rate "$rate")"
  touch "$CONFIG_PATH"
  chmod 600 "$CONFIG_PATH"
  tmp="$(mktemp)"
  awk -v wanted="$port" '$1 != wanted' "$CONFIG_PATH" > "$tmp"
  printf '%s %s\n' "$port" "$rate" >> "$tmp"
  sort -n -k1,1 "$tmp" -o "$tmp"
  install -m 600 "$tmp" "$CONFIG_PATH"
  rm -f "$tmp"
  apply_rules
}

delete_rule() {
  require_root
  local port="$1" tmp
  validate_port "$port"
  touch "$CONFIG_PATH"
  tmp="$(mktemp)"
  awk -v wanted="$port" '$1 != wanted' "$CONFIG_PATH" > "$tmp"
  install -m 600 "$tmp" "$CONFIG_PATH"
  rm -f "$tmp"
  apply_rules
  delete_police_actions_for_port "$port"
}

list_rules() {
  local iface
  iface="$(detect_iface)"
  printf '%-10s %s\n' 'PORT' 'RATE/EACH-DIRECTION'
  if [ -s "$CONFIG_PATH" ]; then
    awk '!/^#/ && NF >= 2 {printf "%-10s %s\n", $1, $2}' "$CONFIG_PATH"
  fi
  printf '\nInterface: %s\n' "$iface"
  printf 'Note: The rate applies separately to the ingress and egress directions of TCP/UDP, not as a combined upload/download value.\n'
}

show_stats() {
  require_root
  ensure_tc
  local iface port rate extra ingress_index egress_index
  iface="$(detect_iface)"
  info "Interface: $iface"
  while read -r port rate extra; do
    [ -n "${port:-}" ] || continue
    [[ "$port" == \#* ]] && continue
    read -r ingress_index egress_index < <(police_indexes "$port")
    info "=== Port $port / ingress / $rate ==="
    tc -s actions get action police index "$ingress_index" || true
    info "=== Port $port / egress / $rate ==="
    tc -s actions get action police index "$egress_index" || true
  done < "$CONFIG_PATH"
}

set_iface() {
  require_root
  local iface="${1:-}"
  [ -n "$iface" ] || die "Usage: ${PROGRAM} set-iface eth0"
  [ -e "/sys/class/net/$iface" ] || die "Interface does not exist: $iface"
  printf '%s\n' "$iface" > "$IFACE_PATH"
  chmod 600 "$IFACE_PATH"
  apply_rules
}

install_service() {
  require_root
  if ! command -v tc >/dev/null 2>&1; then
    apt-get update
    apt-get install -y iproute2
  fi
  install -m 755 "$0" "$INSTALL_PATH"
  touch "$CONFIG_PATH"
  chmod 600 "$CONFIG_PATH"
  cat > "$UNIT_PATH" <<UNIT
[Unit]
Description=Persistent per-port rate limits for 3x-ui
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=$INSTALL_PATH apply
ExecReload=$INSTALL_PATH apply
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  systemctl enable "$PROGRAM.service"
  systemctl restart "$PROGRAM.service"
  info "Installation complete. Example of adding a rule: ${PROGRAM} add 35682 20mbit"
}

uninstall_service() {
  require_root
  ensure_tc
  local iface
  iface="$(detect_iface)"
  systemctl disable --now "$PROGRAM.service" 2>/dev/null || true
  clear_filters "$iface"
  delete_configured_police_actions
  rm -f "$UNIT_PATH" "$INSTALL_PATH" "$CONFIG_PATH" "$IFACE_PATH"
  systemctl daemon-reload
  info "Deleted this script's service, configuration, and tc filters; clsact was not deleted to avoid affecting other programs."
}

usage() {
  cat <<EOF
Usage:
  $PROGRAM install                 Install and enable automatic restoration on boot
  $PROGRAM add PORT RATE           Add/update port rate limit
  $PROGRAM del PORT                Delete port rate limit
  $PROGRAM list                    View configuration
  $PROGRAM stats                   View tc hit and drop statistics
  $PROGRAM apply                   Reapply all rules
  $PROGRAM set-iface IFACE         Manually specify public network interface
  $PROGRAM clear                   Temporarily clear tc rules, keep configuration
  $PROGRAM uninstall               Completely uninstall this script

RATE examples: 500kbit, 10mbit, 1gbit; plain numbers are treated as mbit.
Example: $PROGRAM add 35682 20mbit
EOF
}

command="${1:-}"
case "$command" in
  install) install_service ;;
  add)
    [ "$#" -eq 3 ] || die "Usage: $PROGRAM add PORT RATE"
    save_rule "$2" "$3"
    ;;
  del|delete|remove)
    [ "$#" -eq 2 ] || die "Usage: $PROGRAM del PORT"
    delete_rule "$2"
    ;;
  list) list_rules ;;
  stats|status) show_stats ;;
  apply) apply_rules ;;
  set-iface)
    [ "$#" -eq 2 ] || die "Usage: $PROGRAM set-iface IFACE"
    set_iface "$2"
    ;;
  clear)
    require_root
    ensure_tc
    clear_filters "$(detect_iface)"
    delete_configured_police_actions
    info "Rules temporarily cleared; configuration is retained. Run $PROGRAM apply to restore."
    ;;
  uninstall) uninstall_service ;;
  -h|--help|help|'') usage ;;
  *) die "Unknown command: $command; run $PROGRAM help for help" ;;
esac
