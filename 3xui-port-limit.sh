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
  [ "$(id -u)" -eq 0 ] || die "请使用 root 运行"
}

validate_port() {
  case "${1:-}" in
    ''|*[!0-9]*) die "端口必须是 1-65535 的整数" ;;
  esac
  [ "$1" -ge 1 ] && [ "$1" -le 65535 ] || die "端口必须是 1-65535 的整数"
}

normalize_rate() {
  local rate="${1:-}"
  if [[ "$rate" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    rate="${rate}mbit"
  fi
  [[ "$rate" =~ ^[0-9]+([.][0-9]+)?(kbit|mbit|gbit)$ ]] || \
    die "带宽格式错误；示例：500kbit、10mbit、1gbit，纯数字按 mbit 处理"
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
  [ -n "$iface" ] || die "无法识别公网网卡，请运行：${PROGRAM} set-iface eth0"
  [ -e "/sys/class/net/$iface" ] || die "网卡不存在：$iface"
  printf '%s\n' "$iface"
}

ensure_tc() {
  command -v tc >/dev/null 2>&1 || die "缺少 tc，请先运行：apt-get update && apt-get install -y iproute2"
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
    *) die "不支持的协议族：$1" ;;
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
  # 使用保留区间内的固定索引，让同一端口的 TCP/UDP、IPv4/IPv6 共用令牌桶。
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

  # 先验证完整配置，避免格式错误时清掉当前仍在工作的规则。
  while read -r port rate extra; do
    [ -n "${port:-}" ] || continue
    [[ "$port" == \#* ]] && continue
    [ -z "${extra:-}" ] || die "配置行格式错误：$port $rate $extra"
    validate_port "$port"
    normalize_rate "$rate" >/dev/null
  done < "$CONFIG_PATH"

  ensure_clsact "$iface"
  clear_filters "$iface"

  while read -r port rate extra; do
    [ -n "${port:-}" ] || continue
    [[ "$port" == \#* ]] && continue
    [ -z "${extra:-}" ] || die "配置行格式错误：$port $rate $extra"
    validate_port "$port"
    rate="$(normalize_rate "$rate")"

    read -r ingress_index egress_index < <(police_indexes "$port")
    tc actions delete action police index "$ingress_index" 2>/dev/null || true
    tc actions delete action police index "$egress_index" 2>/dev/null || true

    # 客户端 -> 3x-ui：进入公网端口；3x-ui -> 客户端：从公网端口发出。
    # 每个方向分别共用一个 policer，因此 TCP+UDP、IPv4+IPv6 的合计不会突破所设速率。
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

  info "已应用 $count 条端口限速规则；网卡：$iface；TCP/UDP、IPv4/IPv6、上下行分别限速。"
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
  printf '\n网卡：%s\n' "$iface"
  printf '说明：速率分别应用于 TCP/UDP 的入口和出口方向，不是上下行合计值。\n'
}

show_stats() {
  require_root
  ensure_tc
  local iface port rate extra ingress_index egress_index
  iface="$(detect_iface)"
  info "网卡：$iface"
  while read -r port rate extra; do
    [ -n "${port:-}" ] || continue
    [[ "$port" == \#* ]] && continue
    read -r ingress_index egress_index < <(police_indexes "$port")
    info "=== 端口 $port / ingress / $rate ==="
    tc -s actions get action police index "$ingress_index" || true
    info "=== 端口 $port / egress / $rate ==="
    tc -s actions get action police index "$egress_index" || true
  done < "$CONFIG_PATH"
}

set_iface() {
  require_root
  local iface="${1:-}"
  [ -n "$iface" ] || die "用法：${PROGRAM} set-iface eth0"
  [ -e "/sys/class/net/$iface" ] || die "网卡不存在：$iface"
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
  info "安装完成。添加规则示例：${PROGRAM} add 35682 20mbit"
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
  info "已删除本脚本的服务、配置和 tc 过滤器；未删除 clsact，以免影响其他程序。"
}

usage() {
  cat <<EOF
用法：
  $PROGRAM install                 安装并启用开机自动恢复
  $PROGRAM add PORT RATE           添加/更新端口限速
  $PROGRAM del PORT                删除端口限速
  $PROGRAM list                    查看配置
  $PROGRAM stats                   查看 tc 命中和丢包统计
  $PROGRAM apply                   重新应用全部规则
  $PROGRAM set-iface IFACE         手动指定公网网卡
  $PROGRAM clear                   暂时清除 tc 规则，保留配置
  $PROGRAM uninstall               完整卸载本脚本

RATE 示例：500kbit、10mbit、1gbit；纯数字按 mbit 处理。
例：$PROGRAM add 35682 20mbit
EOF
}

command="${1:-}"
case "$command" in
  install) install_service ;;
  add)
    [ "$#" -eq 3 ] || die "用法：$PROGRAM add PORT RATE"
    save_rule "$2" "$3"
    ;;
  del|delete|remove)
    [ "$#" -eq 2 ] || die "用法：$PROGRAM del PORT"
    delete_rule "$2"
    ;;
  list) list_rules ;;
  stats|status) show_stats ;;
  apply) apply_rules ;;
  set-iface)
    [ "$#" -eq 2 ] || die "用法：$PROGRAM set-iface IFACE"
    set_iface "$2"
    ;;
  clear)
    require_root
    ensure_tc
    clear_filters "$(detect_iface)"
    delete_configured_police_actions
    info "已暂时清除规则；配置仍保留。运行 $PROGRAM apply 可恢复。"
    ;;
  uninstall) uninstall_service ;;
  -h|--help|help|'') usage ;;
  *) die "未知命令：$command；运行 $PROGRAM help 查看帮助" ;;
esac
