#!/bin/sh
# incy-helper-linux — privileged helper for INCY VPN client on Linux.
# Installed by the .deb / .rpm as /usr/lib/incy/incy-helper-linux.sh,
# owned root:root mode 0755 (NOT setuid — it's always invoked via
# pkexec, which checks the polkit policy at /usr/share/polkit-1/actions/
# cc.incy.vpn.policy and prompts the user once).
#
# Whitelist of subcommands kept narrow on purpose: each shell-out below
# is what the GUI would otherwise call directly, but routed through one
# policy action so polkit's `auth_admin_keep` flag can cache the prompt
# across start → stop in the same session (~5 min window).
#
# CALLERS:
#   start-xray-tun  <xray_bin> <config> <pid_file> <log_file> [asset_dir] [tun_name]
#   stop-xray-tun   <pid_file>
#   setup-routes    <tun_iface> <fwmark> <table>
#   cleanup-routes  <tun_iface> <fwmark> <table>
#   killswitch-engage <server_ipv4|-> <port> <true|false> [dns_ipv4...]
#   killswitch-status
#   killswitch-release
#   killswitch-recover (migration before connect; optional without iptables/journal)

set -eu

# Keep connected routes (libvirt bridges, LAN, containers) ahead of our TUN
# default. Otherwise DNS replies/return packets to a guest go back into TUN;
# strict rp_filter can also reject packets arriving from that guest.
# The protocol tag identifies our rules for precise, idempotent cleanup.
INCY_RULE_PROTOCOL=242
INCY_LOCAL_PRIORITY=31888
INCY_TUN_PRIORITY=31889

cleanup_route_family() {
  FAMILY="$1"
  ip "$FAMILY" rule del priority "$INCY_LOCAL_PRIORITY" table main suppress_prefixlength 0 protocol "$INCY_RULE_PROTOCOL" 2>/dev/null || true
  ip "$FAMILY" rule del priority "$INCY_TUN_PRIORITY" not fwmark "$FWMARK" table "$TABLE" protocol "$INCY_RULE_PROTOCOL" 2>/dev/null || true
  # Upgrade cleanup: pre-fix builds installed a rule with auto priority.
  ip "$FAMILY" rule del not fwmark "$FWMARK" table "$TABLE" 2>/dev/null || true
  ip "$FAMILY" route del default dev "$TUN" table "$TABLE" 2>/dev/null || true
}

cleanup_routes() {
  cleanup_route_family -4
  cleanup_route_family -6
}

setup_route_family() {
  FAMILY="$1"
  if ! ip "$FAMILY" route replace default dev "$TUN" table "$TABLE" ||
     ! ip "$FAMILY" rule add priority "$INCY_LOCAL_PRIORITY" table main suppress_prefixlength 0 protocol "$INCY_RULE_PROTOCOL" ||
     ! ip "$FAMILY" rule add priority "$INCY_TUN_PRIORITY" not fwmark "$FWMARK" table "$TABLE" protocol "$INCY_RULE_PROTOCOL"; then
    cleanup_route_family "$FAMILY"
    return 1
  fi
}

setup_routes() {
  cleanup_routes
  setup_route_family -4 || { echo "ERROR: failed to install IPv4 TUN policy routes" >&2; return 1; }
  # IPv6 may be disabled on the host. Do not leave a partial IPv6 policy.
  setup_route_family -6 || true
}

CMD="${1:-}"
shift 2>/dev/null || true

# Bind cleanup to the recorded process incarnation, not a PID/name/port alone.
owned_core_pid() {
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  [ "$1" -gt 1 ] || return 1
  [ -f "$PID_FILE.identity" ] && [ ! -L "$PID_FILE.identity" ] || return 1
  CORE_IDENTITY=$(ps -p "$1" -o lstart= -o uid= 2>/dev/null) || return 1
  [ -n "$CORE_IDENTITY" ] && [ "$CORE_IDENTITY" = "$(cat "$PID_FILE.identity")" ]
}

# Plain resolv.conf fallback: preserve contents (not a symlink to live DNS),
# record what INCY wrote, and never overwrite a later user/DHCP change.
write_plain_dns() {
  RESOLV_TARGET=$(readlink -f /etc/resolv.conf) || return 1
  RESOLV_TEMP=$(mktemp "${RESOLV_TARGET}.incy-restore.XXXXXX") || return 1
  if ! cp -p "$RESOLV_TARGET" "$RESOLV_TEMP" || ! cat "$1" > "$RESOLV_TEMP" || ! mv -f "$RESOLV_TEMP" "$RESOLV_TARGET"; then
    rm -f "$RESOLV_TEMP"
    return 1
  fi
}

capture_plain_dns() {
  for resolver in "$@"; do
    case "$resolver" in ''|*[!0-9a-fA-F:.]*) echo "ERROR: invalid resolver" >&2; return 1 ;; esac
  done
  if [ ! -f /etc/resolv.conf.incy-backup ]; then
    cp -Lp /etc/resolv.conf /etc/resolv.conf.incy-backup || return 1
    chmod 600 /etc/resolv.conf.incy-backup
  fi
  TEMP_DNS=$(mktemp /etc/resolv.conf.incy-write.XXXXXX) || return 1
  for resolver in "$@"; do printf 'nameserver %s\n' "$resolver"; done > "$TEMP_DNS"
  mv "$TEMP_DNS" /etc/resolv.conf.incy-owned || return 1
  write_plain_dns /etc/resolv.conf.incy-owned
}

set_resolved_dns() {
  if ! resolvectl dns "$TUN" "$@" || ! resolvectl domain "$TUN" '~.'; then
    resolvectl revert "$TUN" 2>/dev/null || true
    echo "ERROR: systemd-resolved rejected tunnel DNS" >&2
    return 1
  fi
  resolvectl flush-caches 2>/dev/null || true
}

restore_plain_dns() {
  [ -e /etc/resolv.conf.incy-backup ] || return 0
  if [ -L /etc/resolv.conf.incy-backup ]; then
    echo "ERROR: legacy DNS backup is a live symlink; original DNS cannot be inferred" >&2
    return 1
  fi
  if [ -f /etc/resolv.conf.incy-owned ]; then
    if ! cmp -s /etc/resolv.conf /etc/resolv.conf.incy-owned; then
      # Another owner has changed DNS. Preserve its settings.
      rm -f /etc/resolv.conf.incy-backup /etc/resolv.conf.incy-owned
      return 0
    fi
  fi
  write_plain_dns /etc/resolv.conf.incy-backup || return 1
  rm -f /etc/resolv.conf.incy-backup /etc/resolv.conf.incy-owned
}

# All kill-switch operations share the installed helper's polkit action. Never
# infer absence from a failed per-chain query: nft backends return EACCES/4 even
# for read-only commands. Parse only a successfully obtained complete snapshot.
KS_CHAIN=INCY_KILLSWITCH
KS_JOURNAL=/var/lib/incy/killswitch.pending
ks_lock() {
  # /run is root-owned, so an unprivileged caller cannot replace this lock.
  [ ! -L /run/incy-killswitch.lock ] || return 1
  exec 9>/run/incy-killswitch.lock
  flock -x -w 10 9
}
ks_snapshot() {
  KS_RULES=$(iptables -w 5 -S) || return $?
}
ks_has_chain() {
  printf '%s\n' "$KS_RULES" | grep -Fxq -- "-N $KS_CHAIN"
}
ks_has_jump() {
  printf '%s\n' "$KS_RULES" | grep -Fxq -- "-A OUTPUT -j $KS_CHAIN"
}
ks_mark_pending() {
  [ ! -L /var/lib/incy ] && [ ! -L "$KS_JOURNAL" ] || return 1
  mkdir -p /var/lib/incy || return 1
  chmod 755 /var/lib/incy || return 1
  # Keep this root-owned hint readable by the unelevated client after a crash.
  # The authoritative check still queries iptables, including for old builds.
  (umask 022; printf '1\n' > "$KS_JOURNAL") || return 1
}
ks_remove_rules() {
  ks_snapshot || return $?
  KS_DELETED=0
  while ks_has_jump; do
    # A bounded loop also catches a broken frontend reporting success without
    # deleting anything. Do not flush OUTPUT or unrelated chains/policies.
    [ "$KS_DELETED" -lt 1024 ] || { echo 'ERROR: kill switch jump removal did not converge' >&2; return 1; }
    iptables -w 5 -D OUTPUT -j "$KS_CHAIN" || return $?
    KS_DELETED=$((KS_DELETED + 1))
    ks_snapshot || return $?
  done
  if ks_has_chain; then
    iptables -w 5 -F "$KS_CHAIN" || return $?
    iptables -w 5 -X "$KS_CHAIN" || return $?
  fi
  ks_snapshot || return $?
  if ks_has_chain || ks_has_jump; then
    echo 'ERROR: kill switch rules remain after cleanup' >&2
    return 1
  fi
}
ks_ipv4() {
  case "$1" in ''|*[!0-9.]*) return 1 ;; esac
  printf '%s\n' "$1" | awk -F. '
    NF != 4 { exit 1 }
    { for (i = 1; i <= 4; i++) if ($i !~ /^[0-9]+$/ || length($i) > 3 || $i + 0 > 255) exit 1 }
  '
}
ks_engage() {
  [ "$#" -ge 3 ] && [ "$#" -le 19 ] || { echo 'ERROR: invalid kill switch argument count' >&2; return 2; }
  KS_SERVER="$1"; KS_PORT="$2"; KS_LAN="$3"; shift 3
  [ "$KS_SERVER" = '-' ] || ks_ipv4 "$KS_SERVER" || { echo 'ERROR: kill switch requires an IPv4 endpoint' >&2; return 2; }
  case "$KS_PORT" in ''|*[!0-9]*) return 2 ;; esac
  [ "${#KS_PORT}" -le 5 ] && [ "$KS_PORT" -ge 1 ] && [ "$KS_PORT" -le 65535 ] || return 2
  case "$KS_LAN" in true|false) ;; *) return 2 ;; esac
  for KS_DNS in "$@"; do ks_ipv4 "$KS_DNS" || { echo 'ERROR: invalid IPv4 DNS address' >&2; return 2; }; done
  ks_lock || return $?
  # Journal first: a kill -9 at any later instruction remains recoverable.
  ks_mark_pending || return $?
  ks_remove_rules || return $?
  iptables -w 5 -N "$KS_CHAIN" || return $?
  iptables -w 5 -A "$KS_CHAIN" -o lo -j RETURN || return $?
  iptables -w 5 -A "$KS_CHAIN" -d 127.0.0.0/8 -j RETURN || return $?
  iptables -w 5 -A "$KS_CHAIN" -o tun_incy -j RETURN || return $?
  iptables -w 5 -A "$KS_CHAIN" -m mark --mark 8888 -j RETURN || return $?
  for KS_RANGE in 198.18.0.0/15 224.0.0.0/4 255.255.255.255; do
    iptables -w 5 -A "$KS_CHAIN" -d "$KS_RANGE" -j RETURN || return $?
  done
  if [ "$KS_LAN" = true ]; then
    for KS_RANGE in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16; do
      iptables -w 5 -A "$KS_CHAIN" -d "$KS_RANGE" -j RETURN || return $?
    done
  fi
  if [ "$KS_SERVER" != '-' ]; then
    for KS_PROTOCOL in tcp udp; do
      iptables -w 5 -A "$KS_CHAIN" -d "$KS_SERVER" -p "$KS_PROTOCOL" --dport "$KS_PORT" -j RETURN || return $?
    done
  fi
  for KS_DNS in "$@"; do
    for KS_PROTOCOL in tcp udp; do
      iptables -w 5 -A "$KS_CHAIN" -d "$KS_DNS" -p "$KS_PROTOCOL" --dport 53 -j RETURN || return $?
    done
  done
  iptables -w 5 -A "$KS_CHAIN" -j REJECT --reject-with icmp-admin-prohibited || return $?
  iptables -w 5 -I OUTPUT 1 -j "$KS_CHAIN" || return $?
  ks_snapshot || return $?
  ks_has_chain && ks_has_jump || { echo 'ERROR: kill switch installation could not be verified' >&2; return 1; }
  echo engaged
}

case "$CMD" in

  killswitch-engage)
    ks_engage "$@"
    ;;

  killswitch-status)
    [ "$#" -eq 0 ] || exit 2
    ks_lock
    ks_snapshot
    if ks_has_chain || ks_has_jump; then echo engaged; else echo released; fi
    ;;

  killswitch-release|killswitch-recover)
    [ "$#" -eq 0 ] || exit 2
    ks_lock
    # Do not make a disabled feature a dependency of ordinary TUN connections
    # on nft-only systems. A journal/pending transaction still requires repair.
    if [ "$CMD" = killswitch-recover ] && ! command -v iptables >/dev/null 2>&1 && [ ! -e "$KS_JOURNAL" ]; then
      echo unavailable
      exit 0
    fi
    ks_snapshot
    KS_RESULT=absent
    if ks_has_chain || ks_has_jump; then
      KS_RESULT=released
      ks_mark_pending
    fi
    ks_remove_rules
    # Never clear the recovery hint or print success after any failure.
    rm -f "$KS_JOURNAL"
    echo "$KS_RESULT"
    ;;

  start-xray-tun)
    # xray.exe equivalent on Linux: opens /dev/net/tun, surfaces
    # `tun_incy`. setsid so the child gets its own session and
    # survives a Tauri force-quit; nohup-ish redirection so the
    # parent shell (this script) can exit without SIGHUP'ing xray.
    XRAY_BIN="${1:-}"; XRAY_CFG="${2:-}"
    PID_FILE="${3:-}"; LOG_FILE="${4:-/tmp/incy-xray.log}"
    ASSET_DIR="${5:-}"
    # 6th arg is the expected TUN device name. xray writes it into
    # /sys/class/net/<name> when it opens /dev/net/tun; we poll for
    # the directory to appear. Defaults to `tun_incy` for callers
    # using the standard INCY adapter name.
    TUN_NAME="${6:-tun_incy}"
    [ -n "$XRAY_BIN" ] || { echo "ERROR: xray binary path required" >&2; exit 1; }
    [ -f "$XRAY_BIN" ] || { echo "ERROR: xray binary not found at $XRAY_BIN" >&2; exit 1; }
    [ -f "$XRAY_CFG" ] || { echo "ERROR: xray config not found at $XRAY_CFG" >&2; exit 1; }
    [ -n "$PID_FILE" ] || { echo "ERROR: pid file path required" >&2; exit 1; }

    [ -f "$XRAY_CFG.worker" ] || { echo "ERROR: worker request missing" >&2; exit 1; }

    # Reap any leftover xray from a previous crash — same idea as
    # the macOS helper, but cleaner: just match the absolute path.
    REAPED_OLD=0
    if [ -f "$PID_FILE" ]; then
      OLD_PID=$(cat "$PID_FILE" 2>/dev/null || echo "")
      if owned_core_pid "$OLD_PID"; then
        REAPED_OLD=1
        kill -TERM "$OLD_PID" 2>/dev/null || true
        i=0
        while [ $i -lt 10 ]; do
          kill -0 "$OLD_PID" 2>/dev/null || break
          sleep 0.1
          i=$((i+1))
        done
        owned_core_pid "$OLD_PID" && kill -9 "$OLD_PID" 2>/dev/null || true
      fi
    fi
    # Allow device teardown time only when an orphan was actually killed.
    if [ "$REAPED_OLD" = 1 ]; then sleep 0.3; fi

    : > "$LOG_FILE"
    chmod 0644 "$LOG_FILE" 2>/dev/null || true

    # Export asset dir if provided, then spawn xray detached. Capture
    # PID after `setsid` so the recorded pid is the xray process,
    # not the helper script.
    if [ -n "$ASSET_DIR" ]; then
      XRAY_LOCATION_ASSET="$ASSET_DIR" \
        setsid "$XRAY_BIN" --worker-v1 <"$XRAY_CFG.worker" >>"$LOG_FILE" 2>&1 &
    else
      setsid "$XRAY_BIN" --worker-v1 <"$XRAY_CFG.worker" >>"$LOG_FILE" 2>&1 &
    fi
    XRAY_PID=$!
    echo "$XRAY_PID" > "$PID_FILE"
    ps -p "$XRAY_PID" -o lstart= -o uid= > "$PID_FILE.identity" 2>/dev/null || true
    chmod 0600 "$PID_FILE.identity"
    chmod 0644 "$PID_FILE" 2>/dev/null || true
    # Check immediately; the bounded interface loop below handles slow starts.

    if ! kill -0 "$XRAY_PID" 2>/dev/null; then
      echo "ERROR: xray exited immediately. log:" >&2
      tail -50 "$LOG_FILE" >&2 2>/dev/null || true
      rm -f "$PID_FILE" "$PID_FILE.identity"
      exit 1
    fi

    # Wait up to 30 s for /sys/class/net/$TUN_NAME. xray creates the
    # device synchronously after opening /dev/net/tun, so this
    # usually finishes in <1 s; the long timeout is for cold-start
    # corner cases (kmod load, geoip.dat slurp).
    NEW_TUN="$TUN_NAME"
    i=0
    while [ $i -lt 150 ]; do
      if [ -d "/sys/class/net/$NEW_TUN" ]; then
        break
      fi
      if ! kill -0 "$XRAY_PID" 2>/dev/null; then
        echo "ERROR: xray died waiting for $NEW_TUN. log:" >&2
        tail -50 "$LOG_FILE" >&2 2>/dev/null || true
        rm -f "$PID_FILE" "$PID_FILE.identity"
        exit 1
      fi
      sleep 0.2
      i=$((i+1))
    done

    if [ ! -d "/sys/class/net/$NEW_TUN" ]; then
      echo "ERROR: $NEW_TUN did not appear within 30s. xray log:" >&2
      tail -50 "$LOG_FILE" >&2 2>/dev/null || true
      owned_core_pid "$XRAY_PID" && kill -9 "$XRAY_PID" 2>/dev/null || true
      rm -f "$PID_FILE" "$PID_FILE.identity"
      exit 1
    fi

    echo "$NEW_TUN"
    echo "$XRAY_PID"
    ;;

  stop-xray-tun)
    PID_FILE="${1:-}"
    [ -n "$PID_FILE" ] || { echo "ERROR: pid file path required" >&2; exit 1; }
    if [ -f "$PID_FILE" ]; then
      XRAY_PID=$(cat "$PID_FILE" 2>/dev/null || echo "")
      if owned_core_pid "$XRAY_PID"; then
        kill -TERM "$XRAY_PID" 2>/dev/null || true
        i=0
        while [ $i -lt 10 ]; do
          kill -0 "$XRAY_PID" 2>/dev/null || break
          sleep 0.1
          i=$((i+1))
        done
        owned_core_pid "$XRAY_PID" && kill -9 "$XRAY_PID" 2>/dev/null || true
      fi
      rm -f "$PID_FILE" "$PID_FILE.identity"
    fi
    ;;

  setup-routes)
    # `ip route` + `ip rule` install for our split-table layout.
    # Same TABLE/FWMARK constants the Rust side uses; passing them
    # in keeps the helper agnostic of caller changes.
    TUN="${1:-}"; FWMARK="${2:-}"; TABLE="${3:-}"
    [ -n "$TUN" ] && [ -n "$FWMARK" ] && [ -n "$TABLE" ] || \
      { echo "ERROR: setup-routes <tun> <fwmark> <table>" >&2; exit 1; }
    setup_routes
    ;;

  setup-routes-dns)
    # setup-routes + dns-set одним вызовом.
    #
    # Каждый запуск хелпера — отдельная авторизация polkit. Когда политика
    # установлена, `auth_admin_keep` кеширует её на сессию и лишние вызовы
    # незаметны; но на системах, где политики нет (или она не совпала по
    # пути), polkit откатывается на неявную org.freedesktop.policykit.exec с
    # `auth_admin` — БЕЗ кеша, и пароль спрашивается на каждый вызов. Три
    # подряд окна на подключении — ровно этот случай.
    #
    # Обе операции всё равно идут вплотную и обе после того, как xray поднял
    # TUN. Ошибка DNS возвращается клиенту, который выполняет общий откат.
    #
    # Args: <tun> <fwmark> <table> [dns_ip]
    TUN="${1:-}"; FWMARK="${2:-}"; TABLE="${3:-}"; DNS_IP="${4:-}"
    [ -n "$TUN" ] && [ -n "$FWMARK" ] && [ -n "$TABLE" ] || \
      { echo "ERROR: setup-routes-dns <tun> <fwmark> <table> [dns_ip]" >&2; exit 1; }
    setup_routes

    if [ -n "$DNS_IP" ]; then
      case "$DNS_IP" in
        *[!0-9a-fA-F:.]*) echo "ERROR: invalid dns ip" >&2; exit 1 ;;
      esac
      if command -v resolvectl >/dev/null 2>&1 && \
         systemctl is-active --quiet systemd-resolved 2>/dev/null; then
        set_resolved_dns "$DNS_IP"
      else
        capture_plain_dns "$DNS_IP"
      fi
    fi
    ;;

  cleanup-routes)
    TUN="${1:-}"; FWMARK="${2:-}"; TABLE="${3:-}"
    [ -n "$TUN" ] && [ -n "$FWMARK" ] && [ -n "$TABLE" ] || \
      { echo "ERROR: cleanup-routes <tun> <fwmark> <table>" >&2; exit 1; }
    cleanup_routes
    ;;

  dns-set)
    # Args: <tun_device> <dns_ip>
    # Point the OS at the tunnel resolver while connected.
    #
    # Routing alone can't fix system DNS: the resolver handed out by DHCP is
    # on-link, so its directly-connected route always beats our default route
    # through the tun device, and every lookup leaks to the ISP.
    #
    # Two backends, picked by what the system actually runs:
    #   * systemd-resolved  -> `resolvectl dns <tun> <ip>` + `resolvectl domain
    #     <tun> ~.` The `~.` routing domain makes this link the default route
    #     for ALL names, which is what stops queries going to the per-link ISP
    #     resolver. Nothing to back up: state dies with the link.
    #   * plain /etc/resolv.conf -> rewrite it, keeping a backup alongside.
    TUN="${1:-}"; DNS_IP="${2:-}"
    [ -n "$TUN" ] && [ -n "$DNS_IP" ] || { echo "ERROR: dns-set <tun> <dns_ip>" >&2; exit 1; }
    case "$DNS_IP" in
      *[!0-9a-fA-F:.]*) echo "ERROR: invalid dns ip" >&2; exit 1 ;;
    esac

    if command -v resolvectl >/dev/null 2>&1 && \
       systemctl is-active --quiet systemd-resolved 2>/dev/null; then
      set_resolved_dns "$DNS_IP"
      echo "resolved"
    else
      # Only take a backup on the FIRST capture — a reconnect while already
      # tunnelled must not overwrite it with our own resolver, which would
      # make dns-restore a no-op and strand the user on a dead nameserver.
      capture_plain_dns "$DNS_IP"
      echo "resolvconf"
    fi
    ;;

  dns-restore)
    # Args: [tun_device]
    # Idempotent: safe to call on every disconnect and from crash cleanup.
    TUN="${1:-}"
    if command -v resolvectl >/dev/null 2>&1 && \
       systemctl is-active --quiet systemd-resolved 2>/dev/null; then
      # `revert` drops every per-link override we set (dns + routing domain).
      # The link is usually gone already, in which case this is a harmless
      # no-op and the settings died with it.
      [ -n "$TUN" ] && resolvectl revert "$TUN" 2>/dev/null || true
      resolvectl flush-caches 2>/dev/null || true
    fi
    restore_plain_dns
    echo "OK"
    ;;

  teardown)
    # dns-restore + cleanup-routes + stop-xray-tun одним вызовом.
    #
    # Симметрично setup-routes-dns: на отключении хелпер запускался трижды,
    # то есть три авторизации polkit подряд там, где кеш `auth_admin_keep`
    # не работает. Всё три шага идемпотентны и best-effort — порядок тот же,
    # что был на стороне вызывающего (DNS раньше маршрутов, чтобы резолвер
    # не остался висеть на исчезающем линке).
    #
    # Args: <tun> <fwmark> <table> <pid_file>
    TUN="${1:-}"; FWMARK="${2:-}"; TABLE="${3:-}"; PID_FILE="${4:-}"

    # 1. DNS обратно на системный.
    if command -v resolvectl >/dev/null 2>&1 && \
       systemctl is-active --quiet systemd-resolved 2>/dev/null; then
      [ -n "$TUN" ] && resolvectl revert "$TUN" 2>/dev/null || true
      resolvectl flush-caches 2>/dev/null || true
    fi
    DNS_RESULT=0
    restore_plain_dns || DNS_RESULT=$?

    # 2. Маршруты и правила.
    if [ -n "$TUN" ] && [ -n "$FWMARK" ] && [ -n "$TABLE" ]; then
      cleanup_routes
    fi

    # 3. xray.
    if [ -n "$PID_FILE" ] && [ -f "$PID_FILE" ]; then
      XRAY_PID=$(cat "$PID_FILE" 2>/dev/null || echo "")
      if owned_core_pid "$XRAY_PID"; then
        kill -TERM "$XRAY_PID" 2>/dev/null || true
        i=0
        while [ $i -lt 10 ]; do
          kill -0 "$XRAY_PID" 2>/dev/null || break
          sleep 0.1
          i=$((i+1))
        done
        owned_core_pid "$XRAY_PID" && kill -9 "$XRAY_PID" 2>/dev/null || true
      fi
      rm -f "$PID_FILE" "$PID_FILE.identity"
    fi
    [ "$DNS_RESULT" -eq 0 ] || exit "$DNS_RESULT"
    echo "OK"
    ;;

  standalone-up)
    # Create a PERSISTENT TUN owned by the calling (unprivileged) user, so the
    # JVM can open() + ioctl(TUNSETIFF) it WITHOUT CAP_NET_ADMIN and hand the fd
    # to the native SSTP/OpenConnect/AmneziaWG engine. This is the OpenVPN/
    # wg-quick unprivileged-tun pattern: root creates+owns+ups the device here,
    # the user opens the already-existing device by name afterwards.
    #   standalone-up <tun> <uid> <mtu>
    TUN="${1:-}"; TUN_UID="${2:-}"; MTU="${3:-1400}"
    [ -n "$TUN" ] && [ -n "$TUN_UID" ] || \
      { echo "ERROR: standalone-up <tun> <uid> <mtu>" >&2; exit 1; }
    # Idempotent: remove a stale device from a prior crash first.
    ip tuntap del dev "$TUN" mode tun 2>/dev/null || true
    ip tuntap add dev "$TUN" mode tun user "$TUN_UID"
    ip link set dev "$TUN" mtu "$MTU" up
    echo "OK"
    ;;

  standalone-apply)
    # Apply ALL post-connect networking in ONE invocation, so the whole
    # standalone connect costs only TWO pkexec calls total (standalone-up +
    # standalone-apply) — both covered by a single `auth_admin_keep` prompt.
    # Mirrors setup-routes-dns's "combine to avoid 3 polkit prompts" rationale.
    #   standalone-apply <tun> <cidr> <dns_csv|-> <routes_csv|default>
    # routes_csv: comma-separated "cidr" entries, or the literal "default" for
    # a full tunnel. dns_csv: comma-separated resolvers, or "-" for none.
    TUN="${1:-}"; CIDR="${2:-}"; DNS_CSV="${3:--}"; ROUTES_CSV="${4:-default}"
    [ -n "$TUN" ] && [ -n "$CIDR" ] || \
      { echo "ERROR: standalone-apply <tun> <cidr> <dns_csv|-> <routes_csv|default>" >&2; exit 1; }

    # Address
    ip addr flush dev "$TUN" 2>/dev/null || true
    ip addr add "$CIDR" dev "$TUN"

    # Routes
    if [ "$ROUTES_CSV" = "default" ]; then
      ip route replace default dev "$TUN"
    else
      OLD_IFS="$IFS"; IFS=','
      for R in $ROUTES_CSV; do
        [ -n "$R" ] && ip route replace "$R" dev "$TUN" 2>/dev/null || true
      done
      IFS="$OLD_IFS"
    fi

    # DNS (reuse the same backends as dns-set: systemd-resolved or resolv.conf)
    if [ "$DNS_CSV" != "-" ] && [ -n "$DNS_CSV" ]; then
      if command -v resolvectl >/dev/null 2>&1 && systemctl is-active --quiet systemd-resolved 2>/dev/null; then
        # shellcheck disable=SC2086
        OLD_IFS="$IFS"; IFS=','; set -- $DNS_CSV; IFS="$OLD_IFS"
        set_resolved_dns "$@"
      else
        OLD_IFS="$IFS"; IFS=','; set -- $DNS_CSV; IFS="$OLD_IFS"
        capture_plain_dns "$@"
      fi
    fi
    echo "OK"
    ;;

  standalone-down)
    # Tear down a standalone TUN: restore DNS, delete the persistent device.
    #   standalone-down <tun>
    TUN="${1:-}"
    [ -n "$TUN" ] || { echo "ERROR: standalone-down <tun>" >&2; exit 1; }
    if command -v resolvectl >/dev/null 2>&1; then
      resolvectl revert "$TUN" 2>/dev/null || true
    fi
    DNS_RESULT=0
    restore_plain_dns || DNS_RESULT=$?
    ip tuntap del dev "$TUN" mode tun 2>/dev/null || true
    [ "$DNS_RESULT" -eq 0 ] || exit "$DNS_RESULT"
    echo "OK"
    ;;

  *)
    echo "Usage: incy-helper-linux {start-xray-tun|stop-xray-tun|setup-routes|setup-routes-dns|cleanup-routes|teardown|dns-set|dns-restore|standalone-up|standalone-apply|standalone-down|killswitch-engage|killswitch-status|killswitch-release|killswitch-recover}" >&2
    exit 2
    ;;
esac
