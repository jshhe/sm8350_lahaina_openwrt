#!/system/bin/sh
# Magisk runs service.d scripts in BusyBox ash standalone mode (ASH_STANDALONE=1),
# which forces bare commands (ps, ip, sh, awk) to BusyBox applets and ignores PATH.
# Re-exec under Android's mksh so toybox ip and ps behave normally.
if [ -n "$ASH_STANDALONE" ]; then
    unset ASH_STANDALONE
    exec /system/bin/sh "$0" "$@"
fi
# ==============================================================================
# service_openwrt_autorun.sh
# Magisk late_start service: bring up the OpenWrt 5G router container on boot
# and keep it alive.
#
# Install:
#   adb push service_openwrt_autorun.sh /data/local/tmp/
#   adb shell su -c "mv /data/local/tmp/service_openwrt_autorun.sh /data/openwrt/scripts/"
#   adb shell su -c "chmod 755 /data/openwrt/scripts/service_openwrt_autorun.sh"
# Magisk entry: /data/adb/service.d/00_openwrt.sh ->
#   #!/system/bin/sh
#   unset ASH_STANDALONE
#   exec /system/bin/sh /data/openwrt/scripts/service_openwrt_autorun.sh
#
# Disable without removing:
#   touch /data/openwrt/disable_autorun
# ==============================================================================
# Keep toybox first: BusyBox ip cannot create a named veth peer on this build.
# BusyBox applets are called explicitly through $BB instead.
export PATH=/system/bin:/system/xbin:$PATH

BB=/data/adb/magisk/busybox
LOG=/data/openwrt/logs/autorun.log
PIDFILE=/data/openwrt/run/container.pid
AUTORUN_PIDFILE=/data/openwrt/run/autorun.pid
DISABLE_FLAG=/data/openwrt/disable_autorun
mkdir -p /data/openwrt/logs /data/openwrt/run

log() { echo "$(date '+%F %T') $*" >> "$LOG"; }

# Singleton guard: prevent duplicate autorun daemons from racing on USB/netns.
# PID files survive reboots while PIDs get reused, so verify /proc/<pid>/cmdline.
if [ -f "$AUTORUN_PIDFILE" ]; then
    old=$(cat "$AUTORUN_PIDFILE" 2>/dev/null)
    if [ -n "$old" ] && [ "$old" != "$$" ] && [ -d "/proc/$old" ]; then
        cmd=$(tr '\0' ' ' < "/proc/$old/cmdline" 2>/dev/null)
        case "$cmd" in
            *service_openwrt_autorun*)
                log "another service_openwrt_autorun instance is running (pid $old); exiting"
                exit 0
                ;;
        esac
    fi
fi
echo $$ > "$AUTORUN_PIDFILE"
cleanup_autorun() {
    trap - EXIT INT TERM HUP
    if [ "$(cat "$AUTORUN_PIDFILE" 2>/dev/null)" = "$$" ]; then
        rm -f "$AUTORUN_PIDFILE"
    fi
}
trap cleanup_autorun EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

log "autorun started pid=$$ boot_completed=$(getprop sys.boot_completed 2>/dev/null)"

container_running() {
    [ -f "$PIDFILE" ] || return 1
    pid=$(cat "$PIDFILE" 2>/dev/null)
    [ -n "$pid" ] && [ -d "/proc/$pid" ] || return 1
    # PID reuse guard: the init's root must be the OpenWrt rootfs.
    root=$($BB readlink "/proc/$pid/root" 2>/dev/null)
    case "$root" in
        *openwrt/rootfs*) return 0 ;;
    esac
    return 1
}

container_has_lan() {
    pid=$(cat "$PIDFILE" 2>/dev/null)
    [ -n "$pid" ] && [ -d "/proc/$pid" ] || return 1
    $BB nsenter -t "$pid" -n ip link show eth0 >/dev/null 2>&1
}

ensure_container_fw() {
    pid=$(cat "$PIDFILE" 2>/dev/null)
    [ -n "$pid" ] && [ -d "/proc/$pid" ] || return 0
    if ! $BB nsenter -t "$pid" -m -u -n -p -- /system/bin/chroot /data/openwrt/rootfs /bin/sh -c \
        'export PATH=/usr/sbin:/usr/bin:/sbin:/bin; iptables -t nat -S zone_wan_postrouting 2>/dev/null | grep -q MASQUERADE && iptables -S zone_wan_input >/dev/null 2>&1'; then
        log "container fw3 rules incomplete; restarting firewall"
        $BB nsenter -t "$pid" -m -u -n -p -- /system/bin/chroot /data/openwrt/rootfs /bin/sh -c \
            'export PATH=/usr/sbin:/usr/bin:/sbin:/bin; /etc/init.d/firewall restart' >/dev/null 2>&1
    fi
}

host_has_lan() {
    for iface in eth0 usb0 eth1; do
        ip link show "$iface" >/dev/null 2>&1 && return 0
    done
    return 1
}

# Hot-attach a newly enumerated host USB LAN NIC directly into the running
# OpenWrt container netns (~3-4s, avoids restarting procd or dropping 10.200.1.2).
attach_lan_inplace() {
    pid=$(cat "$PIDFILE" 2>/dev/null)
    [ -n "$pid" ] && [ -d "/proc/$pid" ] || return 1
    lan=""
    for iface in eth0 usb0 eth1; do
        if ip link show "$iface" >/dev/null 2>&1; then
            lan="$iface"
            break
        fi
    done
    [ -n "$lan" ] || return 1

    ip link set "$lan" down 2>/dev/null
    $BB ip link set "$lan" netns "$pid" || return 1
    if [ "$lan" != "eth0" ]; then
        $BB nsenter -t "$pid" -n -- "$BB" ip link set "$lan" name eth0 2>/dev/null || return 1
    fi
    $BB nsenter -t "$pid" -n -- ip link set eth0 up 2>/dev/null
    $BB nsenter -t "$pid" -n -- ip addr add 192.168.2.1/24 dev eth0 2>/dev/null
    $BB nsenter -t "$pid" -m -u -n -p -- /system/bin/chroot /data/openwrt/rootfs /bin/sh -c \
        'export PATH=/usr/sbin:/usr/bin:/sbin:/bin; /etc/init.d/network reload' >/dev/null 2>&1
    sleep 2
    $BB nsenter -t "$pid" -n -- ip link set eth0 up 2>/dev/null
    $BB nsenter -t "$pid" -n -- ip addr add 192.168.2.1/24 dev eth0 2>/dev/null
    $BB nsenter -t "$pid" -n -- ip link set veth-owrt up 2>/dev/null
    $BB nsenter -t "$pid" -n -- ip addr add 10.200.1.2/30 dev veth-owrt 2>/dev/null
    $BB nsenter -t "$pid" -n -- ip route replace default via 10.200.1.1 dev veth-owrt 2>/dev/null

    # Re-apply native IPv6 /64 prefix from active 5G WAN if available.
    v6_net=""
    v6_lan=""
    W=$(find_rmnet_wan)
    W6="${W#v4-}"
    if [ -n "$W6" ]; then
        v6_cidr=$(ip -6 addr show dev "$W6" scope global 2>/dev/null | $BB awk '/inet6/ {print $2; exit}')
        if [ -n "$v6_cidr" ] && [ "${v6_cidr#*/}" = "64" ]; then
            v6_base=$(echo "${v6_cidr%/*}" | cut -d: -f1-4)
            case "$v6_base" in
                *::*|'') : ;;
                *)
                    v6_net="${v6_base}::/64"
                    v6_lan="${v6_base}::1"
                    echo 1 > "/proc/sys/net/ipv6/conf/$W6/forwarding" 2>/dev/null
                    echo 1 > /proc/sys/net/ipv6/conf/veth-host/forwarding 2>/dev/null
                    ip -6 addr add fe80::1/64 dev veth-host 2>/dev/null
                    $BB nsenter -t "$pid" -n -- ip -6 addr add fe80::2/64 dev veth-owrt 2>/dev/null
                    $BB nsenter -t "$pid" -n -- ip -6 route replace default via fe80::1 dev veth-owrt onlink 2>/dev/null
                    $BB nsenter -t "$pid" -n -- ip -6 addr add "$v6_lan/64" dev eth0 2>/dev/null
                    $BB nsenter -t "$pid" -n -- ip -6 route replace "$v6_net" dev eth0 2>/dev/null
                    ip -6 route replace "$v6_net" via fe80::2 dev veth-host onlink table 200 2>/dev/null
                    ip -6 rule del iif "$W6" lookup 200 2>/dev/null
                    ip -6 rule add iif "$W6" lookup 200 pref 1000
                    v6_gw=$(ip -6 route show default table "$W6" 2>/dev/null | $BB awk '/default/ {for (i=1;i<=NF;i++) if ($i=="via") {print $(i+1); exit}}')
                    if [ -n "$v6_gw" ]; then
                        ip -6 route replace default via "$v6_gw" dev "$W6" table 201 2>/dev/null
                        ip -6 rule del from "$v6_net" lookup 201 2>/dev/null
                        ip -6 rule add from "$v6_net" lookup 201 pref 1001
                    fi
                    LAST_V6_NET="$v6_net"
                    log "in-place IPv6 LAN: $v6_lan/64 on eth0"
                    ;;
            esac
        fi
    fi

    $BB nsenter -t "$pid" -m -u -n -p -- /system/bin/chroot /data/openwrt/rootfs /bin/sh -c \
        'export PATH=/usr/sbin:/usr/bin:/sbin:/bin; /etc/init.d/dnsmasq restart; /etc/init.d/odhcpd restart' >/dev/null 2>&1
    if [ -n "$v6_net" ]; then
        ip -6 addr add fe80::1/64 dev veth-host 2>/dev/null
        $BB nsenter -t "$pid" -n -- ip -6 addr add fe80::2/64 dev veth-owrt 2>/dev/null
        $BB nsenter -t "$pid" -n -- ip -6 route replace default via fe80::1 dev veth-owrt onlink 2>/dev/null
        $BB nsenter -t "$pid" -n -- ip -6 addr add "$v6_lan/64" dev eth0 2>/dev/null
        $BB nsenter -t "$pid" -n -- ip -6 route replace "$v6_net" dev eth0 2>/dev/null
        ip -6 route replace "$v6_net" via fe80::2 dev veth-host onlink table 200 2>/dev/null
    fi
    ensure_container_fw
    tune_net_perf
    container_has_lan
}

# Idempotent USB3 xHCI IRQ pinning (A78 cpu4) + surgical msm_irqbalance
# exemption (IGNORED_IRQ= takes GIC hwirqs, not Linux virqs) + host/container
# RPS/RFS tuning (A78 cpu5,6).  Leave r8152 rx-usecs (15) and BQL limit_min (0)
# untouched.
tune_net_perf() {
    conf_src="/vendor/etc/msm_irqbalance.conf"
    conf_dst="/data/openwrt/run/msm_irqbalance.conf"
    changed=0

    xhci_virqs=$($BB awk -F: '/xhci-hcd:usb|dwc3/ {gsub(/[ \t]/, "", $1); if ($1 ~ /^[0-9]+$/) print $1}' /proc/interrupts 2>/dev/null)
    xhci_virqs=$(echo $xhci_virqs)
    xhci_hwirqs=$($BB awk '/xhci-hcd:usb|dwc3/ {
        for (i = 2; i <= NF; i++) {
            if ($i ~ /^GIC/) {
                if ($(i+1) ~ /^[0-9]+$/) print $(i+1)
                break
            }
        }
    }' /proc/interrupts 2>/dev/null)
    xhci_hwirqs=$(echo $xhci_hwirqs)

    if [ -n "$xhci_hwirqs" ] && [ -f "$conf_src" ]; then
        need_irqbal_update=$($BB awk -v irqs="$xhci_hwirqs" '
            BEGIN { n = split(irqs, arr, /[ \t]+/); miss = 1 }
            /^IGNORED_IRQ=/ {
                sub(/\r$/, ""); sub(/[ \t]+$/, "")
                val = "," substr($0, 13) ","
                miss = 0
                for (i = 1; i <= n; i++) {
                    if (arr[i] != "" && index(val, "," arr[i] ",") == 0) { miss = 1; break }
                }
            }
            END { print miss }
        ' "$conf_src" 2>/dev/null)

        if [ "$need_irqbal_update" = "1" ]; then
            ctx=$(ls -Z "$conf_src" 2>/dev/null | $BB awk '{print $1}')
            case "$ctx" in
                u:object_r:*) ;;
                *) ctx="u:object_r:vendor_configs_file:s0" ;;
            esac

            $BB awk -v irqs="$xhci_hwirqs" '
                BEGIN { n = split(irqs, arr, /[ \t]+/); found = 0 }
                /^IGNORED_IRQ=/ {
                    sub(/\r$/, ""); sub(/[ \t]+$/, "")
                    val = substr($0, 13)
                    for (i = 1; i <= n; i++) {
                        irq = arr[i]
                        if (irq == "") continue
                        if (index("," val ",", "," irq ",") == 0) {
                            val = (val == "" ? irq : val "," irq)
                        }
                    }
                    print "IGNORED_IRQ=" val
                    found = 1
                    next
                }
                { print }
                END {
                    if (!found) {
                        val = ""
                        for (i = 1; i <= n; i++) {
                            irq = arr[i]
                            if (irq == "") continue
                            val = (val == "" ? irq : val "," irq)
                        }
                        if (val != "") print "IGNORED_IRQ=" val
                    }
                }
            ' "$conf_src" > "$conf_dst.tmp" 2>/dev/null

            if [ -s "$conf_dst.tmp" ]; then
                stop vendor.msm_irqbalance 2>/dev/null
                if $BB awk -v p="$conf_src" '$2 == p {found=1} END {exit !found}' /proc/mounts 2>/dev/null; then
                    umount "$conf_src" 2>/dev/null
                fi
                cat "$conf_dst.tmp" > "$conf_dst"
                chmod 644 "$conf_dst" 2>/dev/null
                chcon "$ctx" "$conf_dst" 2>/dev/null
                if ! $BB awk -v p="$conf_src" '$2 == p {found=1} END {exit !found}' /proc/mounts 2>/dev/null; then
                    mount -o bind "$conf_dst" "$conf_src" 2>/dev/null
                fi
                start vendor.msm_irqbalance 2>/dev/null
                sleep 1
                log "net-perf: exempted USB3 hwirq(s) [$xhci_hwirqs] (virq=[$xhci_virqs]) in msm_irqbalance.conf"
            fi
            rm -f "$conf_dst.tmp"
        fi
    fi

    # Keep A78 cores (cpu4,5,6) un-isolated from Qualcomm core_ctl so IRQ
    # affinity (cpu4) and RPS (cpu5,6) succeed and persist while screen is off.
    if [ -d /sys/devices/system/cpu/cpu4/core_ctl ]; then
        cc=/sys/devices/system/cpu/cpu4/core_ctl
        if [ -w "$cc/max_cpus" ] && [ "$(cat "$cc/max_cpus" 2>/dev/null)" != "3" ]; then
            echo 3 > "$cc/max_cpus" 2>/dev/null && changed=1
        fi
        if [ -w "$cc/min_cpus" ] && [ "$(cat "$cc/min_cpus" 2>/dev/null)" != "3" ]; then
            echo 3 > "$cc/min_cpus" 2>/dev/null && changed=1
        fi
        [ "$(cat /sys/devices/system/cpu/cpu4/isolate 2>/dev/null)" = "1" ] && sleep 1
    fi

    for irq in $xhci_virqs; do
        aff_file="/proc/irq/$irq/smp_affinity"
        if [ -w "$aff_file" ] && [ "$(cat "$aff_file" 2>/dev/null)" != "10" ]; then
            if echo 10 > "$aff_file" 2>/dev/null; then
                log "net-perf: pinned USB3 IRQ $irq -> cpu4 (smp_affinity=10)"
            fi
        fi
    done

    for kv in \
        "/proc/sys/net/core/rps_sock_flow_entries:32768" \
        "/proc/sys/net/core/flow_limit_cpu_bitmap:60" \
        "/proc/sys/net/core/netdev_budget:600" \
        "/proc/sys/net/core/netdev_max_backlog:2000"
    do
        p="${kv%%:*}"
        v="${kv#*:}"
        if [ -w "$p" ] && [ "$(cat "$p" 2>/dev/null)" != "$v" ]; then
            echo "$v" > "$p" 2>/dev/null && changed=1
        fi
    done

    if [ -d /sys/class/net/veth-host/queues/rx-0 ]; then
        q=/sys/class/net/veth-host/queues/rx-0
        if [ -w "$q/rps_cpus" ] && [ "$(cat "$q/rps_cpus" 2>/dev/null)" != "60" ]; then
            echo 60 > "$q/rps_cpus" 2>/dev/null && changed=1
        fi
        if [ -w "$q/rps_flow_cnt" ] && [ "$(cat "$q/rps_flow_cnt" 2>/dev/null)" != "4096" ]; then
            echo 4096 > "$q/rps_flow_cnt" 2>/dev/null && changed=1
        fi
    fi

    if container_running; then
        pid=$(cat "$PIDFILE" 2>/dev/null)
        ns_changed=$($BB nsenter -t "$pid" -m -u -n -p -- /system/bin/chroot /data/openwrt/rootfs /bin/sh -c '
            export PATH=/usr/sbin:/usr/bin:/sbin:/bin
            c=0
            for dev in veth-owrt eth0; do
                q="/sys/class/net/$dev/queues/rx-0"
                [ -d "$q" ] || continue
                if [ -w "$q/rps_cpus" ] && [ "$(cat "$q/rps_cpus" 2>/dev/null)" != "60" ]; then
                    echo 60 > "$q/rps_cpus" 2>/dev/null && c=1
                fi
                if [ -w "$q/rps_flow_cnt" ] && [ "$(cat "$q/rps_flow_cnt" 2>/dev/null)" != "4096" ]; then
                    echo 4096 > "$q/rps_flow_cnt" 2>/dev/null && c=1
                fi
            done
            if [ -w /proc/sys/net/ipv4/tcp_rmem ]; then
                cur_rmem=$(echo $(cat /proc/sys/net/ipv4/tcp_rmem 2>/dev/null))
                if [ "$cur_rmem" != "4096 131072 524288" ]; then
                    echo "4096 131072 524288" > /proc/sys/net/ipv4/tcp_rmem 2>/dev/null && c=1
                fi
            fi
            echo "$c"
        ' 2>/dev/null)
        [ "$ns_changed" = "1" ] && changed=1
    fi

    if [ "$changed" = "1" ]; then
        log "net-perf: applied host sysctls, RPS/RFS (60/4096), and container tcp_rmem (4096 131072 524288)"
    fi
}

# Find the active 5G interface.  Do not use the system default route: Wi-Fi may
# be the default while 5G still has its own per-network default table.
find_rmnet_wan() {
    dev=$(ip -4 route show table all 2>/dev/null | $BB awk '/^default/ {
        d="";
        for (i=1;i<=NF;i++) if ($i=="dev") { d=$(i+1); break }
        if (d ~ /^rmnet/ || d ~ /^v4-rmnet/) { print d; exit }
    }')
    if [ -n "$dev" ]; then
        echo "$dev"
        return 0
    fi
    for iface in rmnet_data0 rmnet_data1 rmnet_data2 rmnet_data3 rmnet_data4 rmnet_data5 rmnet0 v4-rmnet_data0 v4-rmnet_data1 v4-rmnet_data2 v4-rmnet_data3 v4-rmnet_data4 v4-rmnet_data5; do
        ip -4 addr show "$iface" 2>/dev/null | grep -q 'inet ' || continue
        tbl="${iface#v4-}"
        ip route show table "$tbl" 2>/dev/null | grep -q '^default' || ip route show table "$iface" 2>/dev/null | grep -q '^default' || continue
        echo "$iface"
        return 0
    done
    return 1
}

LAST_WAN_IF=""
LAST_V6_NET=""

# Sync native IPv6 /64 prefix from active 5G WAN into the running container and
# host policy tables (handles both LAN-only -> 5G attach and 5G redial prefix
# changes without restarting OpenWrt).
ensure_wan_v6() {
    W6="$1"
    [ -n "$W6" ] || return 0
    pid=$(cat "$PIDFILE" 2>/dev/null)
    [ -n "$pid" ] && [ -d "/proc/$pid" ] || return 0

    v6_cidr=$(ip -6 addr show dev "$W6" scope global 2>/dev/null | $BB awk '/inet6/ {print $2; exit}')
    [ -n "$v6_cidr" ] && [ "${v6_cidr#*/}" = "64" ] || return 0
    v6_base=$(echo "${v6_cidr%/*}" | cut -d: -f1-4)
    case "$v6_base" in
        *::*|'') return 0 ;;
    esac
    v6_net="${v6_base}::/64"
    v6_lan="${v6_base}::1"

    echo 1 > "/proc/sys/net/ipv6/conf/$W6/forwarding" 2>/dev/null
    echo 1 > /proc/sys/net/ipv6/conf/veth-host/forwarding 2>/dev/null

    prefix_changed=0
    if [ "$v6_net" != "$LAST_V6_NET" ]; then
        prefix_changed=1
        if [ -n "$LAST_V6_NET" ]; then
            ip -6 route del "$LAST_V6_NET" table 200 2>/dev/null
            ip -6 rule del from "$LAST_V6_NET" lookup 201 2>/dev/null
            old_lan="${LAST_V6_NET%/64}1"
            if $BB nsenter -t "$pid" -n ip link show eth0 >/dev/null 2>&1; then
                $BB nsenter -t "$pid" -n -- ip -6 addr del "$old_lan/64" dev eth0 2>/dev/null
                $BB nsenter -t "$pid" -n -- ip -6 route del "$LAST_V6_NET" dev eth0 2>/dev/null
            fi
        fi
    fi

    need_apply=$prefix_changed
    if [ "$need_apply" = "0" ]; then
        ip -6 route show table 200 2>/dev/null | grep -q "$v6_net" || need_apply=1
        if $BB nsenter -t "$pid" -n ip link show eth0 >/dev/null 2>&1; then
            $BB nsenter -t "$pid" -n ip -6 addr show dev eth0 scope global 2>/dev/null | grep -q "$v6_lan" || need_apply=1
        fi
    fi
    [ "$need_apply" = "1" ] || return 0

    ip -6 addr add fe80::1/64 dev veth-host 2>/dev/null
    $BB nsenter -t "$pid" -n -- ip -6 addr add fe80::2/64 dev veth-owrt 2>/dev/null
    $BB nsenter -t "$pid" -n -- ip -6 route replace default via fe80::1 dev veth-owrt onlink 2>/dev/null
    if $BB nsenter -t "$pid" -n ip link show eth0 >/dev/null 2>&1; then
        $BB nsenter -t "$pid" -n -- ip -6 addr add "$v6_lan/64" dev eth0 2>/dev/null
        $BB nsenter -t "$pid" -n -- ip -6 route replace "$v6_net" dev eth0 2>/dev/null
    fi
    ip -6 route replace "$v6_net" via fe80::2 dev veth-host onlink table 200 2>/dev/null
    ip -6 rule del pref 1000 2>/dev/null
    ip -6 rule add iif "$W6" lookup 200 pref 1000
    v6_gw=$(ip -6 route show default table "$W6" 2>/dev/null | $BB awk '/default/ {for (i=1;i<=NF;i++) if ($i=="via") {print $(i+1); exit}}')
    if [ -n "$v6_gw" ]; then
        ip -6 route replace default via "$v6_gw" dev "$W6" table 201 2>/dev/null
        ip -6 rule del pref 1001 2>/dev/null
        ip -6 rule add from "$v6_net" lookup 201 pref 1001
    fi

    if [ "$prefix_changed" = "1" ]; then
        $BB nsenter -t "$pid" -m -u -n -p -- /system/bin/chroot /data/openwrt/rootfs /bin/sh -c \
            'export PATH=/usr/sbin:/usr/bin:/sbin:/bin; /etc/init.d/odhcpd restart' >/dev/null 2>&1
        ip -6 addr add fe80::1/64 dev veth-host 2>/dev/null
        $BB nsenter -t "$pid" -n -- ip -6 addr add fe80::2/64 dev veth-owrt 2>/dev/null
        $BB nsenter -t "$pid" -n -- ip -6 route replace default via fe80::1 dev veth-owrt onlink 2>/dev/null
        if $BB nsenter -t "$pid" -n ip link show eth0 >/dev/null 2>&1; then
            $BB nsenter -t "$pid" -n -- ip -6 addr add "$v6_lan/64" dev eth0 2>/dev/null
            $BB nsenter -t "$pid" -n -- ip -6 route replace "$v6_net" dev eth0 2>/dev/null
        fi
        ip -6 route replace "$v6_net" via fe80::2 dev veth-host onlink table 200 2>/dev/null
        LAST_V6_NET="$v6_net"
        log "5G IPv6 LAN attached/refreshed: $v6_lan/64 (wan=$W6)"
    fi
}

# Android's netd resets ip_forward and the policy rules when the network
# changes (hotspot off, USB NIC plug, 5G reconnect).  Re-assert them, and
# auto-attach 5G IPv4/IPv6 WAN when a SIM/5G link arrives after LAN-only boot.
ensure_wan() {
    [ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)" = "1" ] || echo 1 > /proc/sys/net/ipv4/ip_forward
    [ "$(cat /proc/sys/net/ipv6/conf/all/forwarding 2>/dev/null)" = "1" ] || echo 1 > /proc/sys/net/ipv6/conf/all/forwarding

    if ip link show veth-host >/dev/null 2>&1; then
        ip route show table 100 2>/dev/null | grep -q '10.200.1.0/30' || ip route replace 10.200.1.0/30 dev veth-host table 100
        ip rule | grep -q 'to 10.200.1.0/30 lookup main' || ip rule add to 10.200.1.0/30 lookup main pref 90
    fi

    W=$(ip route show table 100 2>/dev/null | $BB awk '/^default/ {for (i=1;i<=NF;i++) if ($i=="dev") {print $(i+1); exit}}')
    case "$W" in
        rmnet*|v4-rmnet*)
            ip -4 addr show "$W" 2>/dev/null | grep -q 'inet ' || W=""
            ;;
        *) W="" ;;
    esac
    if [ -z "$W" ]; then
        W=$(find_rmnet_wan)
    fi
    case "$W" in
        rmnet*|v4-rmnet*)
            echo 0 > /proc/sys/net/ipv4/conf/all/rp_filter 2>/dev/null
            echo 0 > /proc/sys/net/ipv4/conf/veth-host/rp_filter 2>/dev/null
            echo 0 > "/proc/sys/net/ipv4/conf/$W/rp_filter" 2>/dev/null

            W_TBL="${W#v4-}"
            G=$(ip route get 8.8.8.8 oif "$W" 2>/dev/null | $BB awk '{for (i=1;i<=NF;i++) if ($i=="via") {print $(i+1); exit}}')
            [ -n "$G" ] || G=$(ip route show table "$W" 2>/dev/null | $BB awk '/^default/ {for (i=1;i<=NF;i++) if ($i=="via") {print $(i+1); exit}}')
            [ -n "$G" ] || G=$(ip route show table "$W_TBL" 2>/dev/null | $BB awk '/^default/ {for (i=1;i<=NF;i++) if ($i=="via") {print $(i+1); exit}}')
            if [ -n "$G" ]; then
                ip route replace default via "$G" dev "$W" table 100
            else
                ip route replace default dev "$W" table 100
            fi
            ip rule del pref 100 2>/dev/null
            ip rule del pref 101 2>/dev/null
            ip rule add from 10.200.1.0/30 lookup 100 pref 100
            ip rule add iif "$W" to 10.200.1.0/30 lookup main pref 101
            ip rule | grep -q 'to 10.200.1.0/30 lookup main' || ip rule add to 10.200.1.0/30 lookup main pref 90

            IPT="iptables"
            command -v iptables-legacy >/dev/null 2>&1 && IPT="iptables-legacy"
            $IPT -t nat -S POSTROUTING 2>/dev/null | grep -q -- "-s 10.200.1.0/30 -o $W -j MASQUERADE" \
                || $IPT -t nat -I POSTROUTING -s 10.200.1.0/30 -o "$W" -j MASQUERADE 2>/dev/null
            $IPT -S FORWARD 2>/dev/null | grep -q -- "-i veth-host -o $W -j ACCEPT" \
                || $IPT -I FORWARD -i veth-host -o "$W" -j ACCEPT 2>/dev/null
            $IPT -S FORWARD 2>/dev/null | grep -q -- "-i $W -o veth-host.*RELATED,ESTABLISHED.*ACCEPT" \
                || $IPT -I FORWARD -i "$W" -o veth-host -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null

            if [ "$W" != "$LAST_WAN_IF" ]; then
                LAST_WAN_IF="$W"
                log "5G WAN attached/updated: $W (gw=${G:-direct})"
            fi
            ensure_wan_v6 "$W_TBL"
            ;;
        *)
            LAST_WAN_IF=""
            ;;
    esac
}

# Wait for Android to finish booting before starting OpenWrt, so boot-complete
# fires promptly and resets Magisk bootloop.
i=0
while [ "$(getprop sys.boot_completed)" != "1" ] && [ $i -lt 90 ]; do
    sleep 2
    i=$((i+1))
done
log "boot_completed=$(getprop sys.boot_completed 2>/dev/null) (waited $((i * 2))s)"

if [ -f "$DISABLE_FLAG" ]; then
    log "disable_autorun present ($DISABLE_FLAG); skipping initial startup"
else
    # Optional headless power tuning (only when explicitly enabled).
    if [ -f "/data/openwrt/enable_headless" ] && [ -f "/data/openwrt/scripts/05_headless_power_control.sh" ]; then
        /system/bin/sh /data/openwrt/scripts/05_headless_power_control.sh > /data/openwrt/logs/power.log 2>&1
    fi

    # Give 5G data a brief head start only when a SIM is physically present;
    # otherwise boot straight into LAN-only mode so eth0 DHCP and LuCI are
    # ready immediately and ensure_wan() attaches 5G automatically later.
    IF=""
    SIM_STATE=$(getprop gsm.sim.state 2>/dev/null)
    case "$SIM_STATE" in
        ABSENT|ABSENT,ABSENT|NOT_READY|NOT_READY,NOT_READY|'')
            IF=$(find_rmnet_wan)
            ;;
        *)
            i=0
            while [ $i -lt 15 ]; do
                IF=$(find_rmnet_wan)
                [ -n "$IF" ] && break
                sleep 2
                i=$((i+1))
            done
            ;;
    esac
    log "WAN interface: ${IF:-none} (sim=${SIM_STATE:-unknown})"

    if container_running; then
        log "container already running, skip"
    else
        # Wait briefly for the USB LAN NIC so the container gets its LAN port on first start.
        i=0
        while ! host_has_lan && [ $i -lt 10 ]; do
            sleep 2
            i=$((i+1))
        done

        log "starting OpenWrt container (WAN=${IF:-none})"
        /system/bin/sh /data/openwrt/scripts/04_start_openwrt_and_network.sh >> "$LOG" 2>&1
        log "04 exit=$?"
    fi

    ensure_wan
    tune_net_perf
fi

# Watchdog: fast 5s liveness + USB LAN hot-attach (+ fast 5s WAN attach while
# waiting in LAN-only mode); heavier WAN/fw/net-perf checks run every 6th tick (30s).
# Create /data/openwrt/disable_autorun to pause.
TICK=0
while true; do
    sleep 5
    [ -f "$DISABLE_FLAG" ] && continue
    TICK=$((TICK + 1))

    if [ $((TICK % 6)) -eq 0 ] || [ -z "$LAST_WAN_IF" ]; then
        ensure_wan
    fi
    if [ $((TICK % 6)) -eq 0 ]; then
        tune_net_perf
    fi

    if ! container_running; then
        log "container not running, restarting"
        /system/bin/sh /data/openwrt/scripts/04_start_openwrt_and_network.sh >> "$LOG" 2>&1
        log "04 exit=$?"
        ensure_wan
    elif ! container_has_lan; then
        if host_has_lan; then
            log "USB LAN NIC appeared; hot-attaching in-place"
            if attach_lan_inplace; then
                log "in-place LAN attach succeeded"
                ensure_wan
            else
                log "in-place LAN attach failed; falling back to full 04 restart"
                /system/bin/sh /data/openwrt/scripts/04_start_openwrt_and_network.sh >> "$LOG" 2>&1
                log "04 exit=$?"
            fi
        fi
        [ $((TICK % 6)) -eq 0 ] && ensure_container_fw
    else
        [ $((TICK % 6)) -eq 0 ] && ensure_container_fw
    fi
done
