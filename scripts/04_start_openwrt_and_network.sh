#!/system/bin/sh
# Magisk runs boot scripts with BusyBox ash in "standalone" mode
# (ASH_STANDALONE=1): every command without a slash -- ps, ip, awk, readlink --
# then resolves to a BusyBox applet regardless of PATH.  BusyBox ps has no -A
# (container PID detection and leak cleanup silently find nothing) and BusyBox
# ip cannot create a named veth peer.  Re-exec under Android's mksh.
if [ -n "$ASH_STANDALONE" ]; then
    unset ASH_STANDALONE
    exec /system/bin/sh "$0" "$@"
fi
# Android's toybox ip is required for named veth pairs and netns operations.
# Magisk's PATH can put BusyBox ip first, which silently fails to create the
# peer; keep toybox first and call BusyBox only via $BB.
export PATH=/system/bin:/system/xbin:$PATH
# ==============================================================================
# 04_start_openwrt_and_network.sh
# Start the OpenWrt chroot, move the USB LAN NIC into its netns, create a veth
# WAN pair, and route the container through the Android 5G modem.
#
# Track A (stock kernel): mount+UTS+net namespaces, no PID namespace.
# Track B (custom kernel): adds PID namespace; IPv4 + native IPv6 /64.
#
# IPv6 design note: do NOT use NAT66. Share the carrier /64 with the LAN via
# routing + RA; see IPV6_NOTES.md.
#
# Run as root (adb shell su -c "sh /data/openwrt/scripts/04_start_openwrt_and_network.sh").
# ==============================================================================

ROOTFS="/data/openwrt/rootfs"
STATE_DIR="/data/openwrt"
RUN_DIR="/data/openwrt/run"
LOG_DIR="/data/openwrt/logs"
LAN_IF="${LAN_IF:-eth0}"
VETH_HOST="veth-host"
VETH_OWRT="veth-owrt"
HOST_IP="10.200.1.1"
OWRT_IP="10.200.1.2"
HOST_NET="10.200.1.0/30"
TABLE_ID=100
CONTAINER_PID=""
CONTAINER_STARTED=0
LOCK_DIR="$RUN_DIR/04.lock.d"
LOCK_HELD=0

log() { echo "[$(date +%H:%M:%S)] $*"; }

# Find the active 5G interface.  The system default route may be Wi-Fi, so check
# each rmnet interface for an IPv4 address and its own default table.
find_rmnet_wan() {
    # Find the first IPv4 default route whose device is an rmnet (or CLAT v4-rmnet) interface.
    # This is more reliable than probing per-interface tables, which can be
    # temporarily empty while Android reconnects the PDN.
    dev=$(ip -4 route show table all 2>/dev/null | awk '/^default/ {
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

# ------------------------------------------------------------------------------
# Kill every process that belongs to the OpenWrt container.  PID files are not
# enough: a failed startup leaves the PID-namespace init and its children alive,
# and killing only the unshare wrapper does not tear the namespace down.
#
# Killing the namespace init (procd) makes the kernel terminate every other
# process in that PID namespace, so we only inspect procd + wrapper PIDs instead
# of spawning readlink/cat for every process on the phone (that took minutes).
# ------------------------------------------------------------------------------
kill_container_tree() {
    sig="$1"
    list=""

    for pid in $(ps -A -o PID,NAME 2>/dev/null | awk '$2=="procd" {print $1}'); do
        [ "$pid" = "$$" ] && continue
        root=$(readlink "/proc/$pid/root" 2>/dev/null) || continue
        case "$root" in
            "$ROOTFS"|"$ROOTFS"/*) list="$list $pid" ;;
        esac
    done

    # The unshare/chroot wrappers keep the host root, so match their cmdline.
    for pid in $(ps -A -o PID,ARGS 2>/dev/null | grep -E "unshare.*$ROOTFS|chroot.*$ROOTFS" | grep -v grep | awk '{print $1}'); do
        [ "$pid" = "$$" ] && continue
        list="$list $pid"
    done

    if [ -n "$list" ]; then
        log "killing container processes (-$sig): $(echo $list | wc -w)"
        kill "-$sig" $list 2>/dev/null
    fi
}

# Slow fallback for an abnormal state where the namespace init is already gone
# but some chrooted process survived.  Only used when the fast path leaves
# processes behind.
kill_container_rootfs_fallback() {
    sig="$1"
    list=""
    for p in /proc/[0-9]*; do
        pid=${p#/proc/}
        [ "$pid" = "$$" ] && continue
        root=$(readlink "$p/root" 2>/dev/null) || continue
        case "$root" in
            "$ROOTFS"|"$ROOTFS"/*) list="$list $pid" ;;
        esac
    done
    if [ -n "$list" ]; then
        log "fallback killing rootfs processes (-$sig): $(echo $list | wc -w)"
        kill "-$sig" $list 2>/dev/null
    fi
}

cleanup_old_container() {
    if [ -f "$RUN_DIR/container.pid" ]; then
        log "Stopping previous container (pid file: $(cat "$RUN_DIR/container.pid" 2>/dev/null))"
    fi
    kill_container_tree TERM
    sleep 2
    kill_container_tree KILL
    sleep 1
    if ps -A -o PID,NAME 2>/dev/null | awk '$2=="procd"' | grep -q .; then
        kill_container_rootfs_fallback KILL
    fi
    rm -f "$RUN_DIR/container.pid"
    # Remove stale veth pairs from earlier failed attempts.  The toybox/busybox
    # split is important: toybox creates a correct pair only with "name ...".
    for v in "$VETH_HOST" veth0 veth1; do
        ip link show "$v" >/dev/null 2>&1 && ip link del "$v" 2>/dev/null
    done
}

cleanup_on_exit() {
    status=$?
    trap - EXIT INT TERM HUP
    if [ "$status" -ne 0 ] && [ "$CONTAINER_STARTED" = "1" ]; then
        log "ERROR: container startup failed; cleaning up leaked processes"
        kill_container_tree TERM
        sleep 2
        kill_container_tree KILL
        rm -f "$RUN_DIR/container.pid"
    fi
    [ "$LOCK_HELD" = "1" ] && rm -rf "$LOCK_DIR"
}
# Convert termination signals into non-zero exit so cleanup_on_exit runs once
# and the script cannot resume past an interrupted sleep without holding the lock.
trap cleanup_on_exit EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

[ -d "$ROOTFS" ] || { log "ERROR: $ROOTFS not found; run 03_setup_openwrt_rootfs.sh first"; exit 1; }
mkdir -p "$STATE_DIR" "$RUN_DIR" "$LOG_DIR"

# Serialize 04: autorun, a manual run, or a stale watchdog must never create
# veth pairs/containers at the same time.
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    old=$(cat "$LOCK_DIR/pid" 2>/dev/null)
    if [ -n "$old" ] && [ -d "/proc/$old" ] && [ "$old" != "$$" ]; then
        # Lock directories survive sudden reboots while PIDs get reused:
        # verify the PID actually belongs to 04_start_openwrt_and_network.sh.
        cmd=$(tr '\0' ' ' < "/proc/$old/cmdline" 2>/dev/null)
        case "$cmd" in
            *04_start_openwrt_and_network*)
                log "another 04 instance is running (pid $old); exiting"
                exit 0
                ;;
        esac
        log "removing stale 04 lock (pid $old is not 04)"
    fi
    rm -rf "$LOCK_DIR"
    mkdir "$LOCK_DIR" 2>/dev/null || { log "ERROR: cannot acquire 04 lock"; exit 1; }
fi
echo $$ > "$LOCK_DIR/pid"
LOCK_HELD=1

# ------------------------------------------------------------------------------
# Locate BusyBox. Android's toybox ip does not implement 'ip link ... netns';
# Magisk/KernelSU BusyBox does.
# ------------------------------------------------------------------------------
BB=""
for b in /data/adb/magisk/busybox /data/adb/ksu/bin/busybox /system/bin/busybox /system/xbin/busybox; do
    if [ -x "$b" ]; then
        BB="$b"
        break
    fi
done
[ -n "$BB" ] || { log "ERROR: busybox not found; install Magisk/KernelSU first"; exit 1; }
BB_IP="$BB ip"
log "busybox: $BB"

# Kill any previous/leaked container before doing anything else.  The old netns
# may still own eth0, and stale veth pairs break the next startup.
cleanup_old_container

# ------------------------------------------------------------------------------
# Find the 5G WAN interface. Prefer the clat IPv4 interface when Android has
# created one (IPv6-only carrier + 464XLAT).
# ------------------------------------------------------------------------------
# Pick the interface that actually carries the default IPv4 route.
# The active 5G PDN is not fixed: it may be rmnet_data0, rmnet_data1,
# rmnet_data2, etc. depending on the carrier/SIM state.
# If no SIM is inserted or 5G is not up yet, start OpenWrt in LAN-only mode
# (eth0 DHCP + LuCI ready) so service_openwrt_autorun.sh can auto-attach 5G
# IPv4/IPv6 WAN later via ensure_wan().
RMNET_IF=$(ip route get 8.8.8.8 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="dev") {print $(i+1); exit}}')
case "$RMNET_IF" in
    rmnet*|v4-rmnet*) ;;
    *)
        RMNET_IF=$(find_rmnet_wan)
        ;;
esac
# Give the modem a short grace period only when a SIM is physically present.
if [ -z "$RMNET_IF" ]; then
    SIM_STATE=$(getprop gsm.sim.state 2>/dev/null)
    case "$SIM_STATE" in
        ABSENT|ABSENT,ABSENT|NOT_READY|NOT_READY,NOT_READY|'') ;;
        *)
            for i in 1 2 3 4 5; do
                RMNET_IF=$(find_rmnet_wan)
                [ -n "$RMNET_IF" ] && break
                sleep 2
            done
            ;;
    esac
fi
if [ -n "$RMNET_IF" ]; then
    log "5G WAN (IPv4): $RMNET_IF"
else
    log "WARN: no active rmnet interface (sim=${SIM_STATE:-unknown}); starting in LAN-only mode (WAN will auto-attach when 5G comes up)"
fi

# ------------------------------------------------------------------------------
# Native IPv6 prefix detection. We share the carrier /64 with the LAN (same as
# Android hotspot) instead of using NAT66. Only /64 is handled:
#   rmnet_dataX: 2001:db8:1234:5678:..../64
#   LAN eth0:    2001:db8:1234:5678::1/64 + RA
# ------------------------------------------------------------------------------
V6_CIDR=""
V6_NET=""
V6_LAN_ADDR=""
RMNET_V6_IF="${RMNET_IF#v4-}"
if [ -n "$RMNET_V6_IF" ]; then
    V6_CIDR=$(ip -6 addr show dev "$RMNET_V6_IF" scope global 2>/dev/null | awk '/inet6/ {print $2; exit}')
fi
if [ -n "$V6_CIDR" ]; then
    V6_PLEN=${V6_CIDR#*/}
    V6_ADDR=${V6_CIDR%/*}
    if [ "$V6_PLEN" = "64" ]; then
        V6_BASE=$(echo "$V6_ADDR" | cut -d: -f1-4)
        case "$V6_BASE" in
            *::*|'') : ;;
            *) V6_NET="${V6_BASE}::/64"; V6_LAN_ADDR="${V6_BASE}::1" ;;
        esac
    fi
fi
if [ -n "$V6_NET" ]; then
    log "Native IPv6 prefix: $V6_NET (no NAT66)"
elif [ -n "$RMNET_IF" ]; then
    log "WARN: no global /64 on $RMNET_V6_IF; IPv6 LAN disabled"
fi

# ------------------------------------------------------------------------------
# Find the USB NIC (standard USB-PD docks enumerate eth0 natively).
# ------------------------------------------------------------------------------
if ! ip link show "$LAN_IF" >/dev/null 2>&1; then
    for iface in eth0 usb0 eth1; do
        if ip link show "$iface" >/dev/null 2>&1; then
            LAN_IF="$iface"
            break
        fi
    done
fi
if ip link show "$LAN_IF" >/dev/null 2>&1; then
    log "LAN NIC: $LAN_IF"
else
    log "WARN: LAN NIC $LAN_IF not present; plug the Type-C dock/2.5G adapter"
fi

# ------------------------------------------------------------------------------
# Namespace flags. Mount/UTS/net exist on the stock kernel; PID/IPC appear only
# after the custom kernel is flashed.
# ------------------------------------------------------------------------------
UNSHARE="$BB unshare"
if [ ! -x "$BB" ]; then
    UNSHARE="unshare"
fi

if ! $UNSHARE -p -f true 2>/dev/null; then
    log "ERROR: kernel lacks CONFIG_PID_NS; refusing to run /sbin/init in host PID namespace!"
    exit 1
fi

NS_FLAGS="-m -u -n -p -f"
if $UNSHARE -i true 2>/dev/null; then
    NS_FLAGS="-m -u -n -i -p -f"
fi
log "unshare flags: $NS_FLAGS"

# ------------------------------------------------------------------------------
# Start the container. With -p -f, unshare forks a child that becomes PID 1 in
# the new PID namespace, so mounting proc inside gives an isolated /proc and
# procd can never signal Android host processes.
# ------------------------------------------------------------------------------
mkdir -p "$ROOTFS/tmp/run" "$ROOTFS/tmp/lock"

$UNSHARE $NS_FLAGS /system/bin/sh -c '
    ROOTFS="$1"
    mount --make-rslave / 2>/dev/null
    mount -t proc proc "$ROOTFS/proc" 2>/dev/null
    mount --bind /dev "$ROOTFS/dev" 2>/dev/null
    mount --bind /dev/pts "$ROOTFS/dev/pts" 2>/dev/null
    mount --bind /sys "$ROOTFS/sys" 2>/dev/null
    export PATH=/usr/sbin:/usr/bin:/sbin:/bin
    exec /system/bin/chroot "$ROOTFS" /sbin/init
' sh "$ROOTFS" </dev/null >$LOG_DIR/init.log 2>&1 &
UNSHARE_PID=$!
# From here on a failed startup must tear the new container down again.
CONTAINER_STARTED=1

# Wait for the PID-namespace init (the only child of the unshare wrapper)
# instead of racing a fixed sleep.  Using the wrapper PID as container PID
# leaves the real init alive when startup fails.
CONTAINER_PID=""
i=0
while [ $i -lt 20 ]; do
    CONTAINER_PID=$(pgrep -P "$UNSHARE_PID" 2>/dev/null | head -n 1)
    [ -n "$CONTAINER_PID" ] || CONTAINER_PID=$(ps -A -o PID,PPID 2>/dev/null | awk -v p="$UNSHARE_PID" '$2==p {print $1; exit}')
    [ -n "$CONTAINER_PID" ] && break
    [ -d "/proc/$UNSHARE_PID" ] || break
    sleep 1
    i=$((i+1))
done
# Never fall back to "any process whose root is the rootfs": with leaked
# instances around, that picked the oldest dead container and moved eth0 into it.
[ -n "$CONTAINER_PID" ] || { log "ERROR: container init not found; check $LOG_DIR/init.log"; exit 1; }
echo "$CONTAINER_PID" > "$RUN_DIR/container.pid"
log "unshare wrapper PID: $UNSHARE_PID, container init PID: $CONTAINER_PID"
[ -d "/proc/$CONTAINER_PID" ] || { log "ERROR: container exited; check $LOG_DIR/init.log"; exit 1; }

# ------------------------------------------------------------------------------
# Move the physical LAN NIC into the container netns.
# ------------------------------------------------------------------------------
if ip link show "$LAN_IF" >/dev/null 2>&1; then
    ip link set "$LAN_IF" down 2>/dev/null
    if ! $BB_IP link set "$LAN_IF" netns "$CONTAINER_PID"; then
        log "ERROR: failed to move $LAN_IF into container netns"
        exit 1
    fi
    log "moved $LAN_IF -> container"
else
    log "WARN: $LAN_IF not present; starting WAN-only"
fi

# ------------------------------------------------------------------------------
# Create the veth WAN pair.
# Android toybox requires the explicit "name <if>" form for a named veth pair.
# BusyBox's ip returns success but does not create the peer on this build, so
# use toybox for creation and BusyBox only for the netns move.
# ------------------------------------------------------------------------------
ip link del "$VETH_HOST" 2>/dev/null
if ! ip link add name "$VETH_HOST" type veth peer name "$VETH_OWRT" 2>/dev/null; then
    log "ERROR: failed to create veth pair"
    exit 1
fi
if ! ip link show "$VETH_OWRT" >/dev/null 2>&1; then
    log "ERROR: veth peer $VETH_OWRT was not created"
    ip link del "$VETH_HOST" 2>/dev/null
    exit 1
fi
if ! $BB_IP link set "$VETH_OWRT" netns "$CONTAINER_PID"; then
    log "ERROR: failed to move $VETH_OWRT into container netns"
    exit 1
fi

ip addr flush dev "$VETH_HOST" 2>/dev/null
ip addr add "$HOST_IP/30" dev "$VETH_HOST"
ip link set "$VETH_HOST" up

# ------------------------------------------------------------------------------
# Configure the container side.
# ------------------------------------------------------------------------------
# Android 14 toybox nsenter resolves -t PID to /proc/0 and fails.
# Magisk BusyBox nsenter works; prefer it.
NSENTER="$BB nsenter"
if [ ! -x "$BB" ]; then
    NSENTER="nsenter"
fi

$NSENTER -t "$CONTAINER_PID" -n -- ip link set lo up
$NSENTER -t "$CONTAINER_PID" -n -- ip link set "$VETH_OWRT" up
$NSENTER -t "$CONTAINER_PID" -n -- ip addr add "$OWRT_IP/30" dev "$VETH_OWRT" 2>/dev/null
$NSENTER -t "$CONTAINER_PID" -n -- ip route replace default via "$HOST_IP" dev "$VETH_OWRT"

# Normalize the USB NIC name to eth0 inside the container.
$NSENTER -t "$CONTAINER_PID" -n -- ip link set "$LAN_IF" down 2>/dev/null
$NSENTER -t "$CONTAINER_PID" -n -- "$BB" ip link set "$LAN_IF" name eth0 2>/dev/null
$NSENTER -t "$CONTAINER_PID" -n -- ip link set eth0 up 2>/dev/null

owrt_exec() {
    $NSENTER -t "$CONTAINER_PID" -m -u -n -p -- /system/bin/chroot "$ROOTFS" /bin/sh -c "export PATH=/usr/sbin:/usr/bin:/sbin:/bin; $*"
}

# Wait for ubusd + netifd to finish booting before reloading network.
i=0
while [ $i -lt 15 ]; do
    if owrt_exec "ubus list network.interface.wan >/dev/null 2>&1"; then
        break
    fi
    sleep 1
    i=$((i+1))
done
owrt_exec "/etc/init.d/network reload" 2>/dev/null
# netifd applies 'network reload' asynchronously; let it settle before
# adding the IPv6 LAN address and restarting firewall at the end.
sleep 2
$NSENTER -t "$CONTAINER_PID" -n -- ip link set "$VETH_OWRT" up 2>/dev/null
$NSENTER -t "$CONTAINER_PID" -n -- ip addr add "$OWRT_IP/30" dev "$VETH_OWRT" 2>/dev/null
$NSENTER -t "$CONTAINER_PID" -n -- ip route replace default via "$HOST_IP" dev "$VETH_OWRT" 2>/dev/null
owrt_exec "/etc/init.d/dnsmasq restart" 2>/dev/null

# Native IPv6: the LAN address, /64 route and odhcpd/dnsmasq restarts are done
# in the host-forwarding block below, after netifd's reload has settled.
# (Adding them here got flushed by the asynchronous 'network reload'.)

# ------------------------------------------------------------------------------
# Host forwarding.
# ------------------------------------------------------------------------------
echo 1 > /proc/sys/net/ipv4/ip_forward
echo 1 > /proc/sys/net/ipv6/conf/all/forwarding
echo 0 > /proc/sys/net/ipv4/conf/all/rp_filter 2>/dev/null
echo 0 > "/proc/sys/net/ipv4/conf/$VETH_HOST/rp_filter" 2>/dev/null
[ -n "$RMNET_IF" ] && echo 0 > "/proc/sys/net/ipv4/conf/$RMNET_IF/rp_filter" 2>/dev/null

# Native IPv6 forwarding: packets arriving from the 5G interface for the LAN /64
# go to veth-host (table 200), not back out the 5G interface. Packets to the
# host's own address in the /64 are caught by the local table (rule 0) first.
if [ -n "$V6_NET" ] && [ -n "$RMNET_V6_IF" ]; then
    echo 1 > /proc/sys/net/ipv6/conf/all/forwarding
    echo 1 > "/proc/sys/net/ipv6/conf/$RMNET_V6_IF/forwarding" 2>/dev/null
    echo 1 > "/proc/sys/net/ipv6/conf/$VETH_HOST/forwarding" 2>/dev/null
    ip -6 addr add fe80::1/64 dev "$VETH_HOST" 2>/dev/null
    # Give the container side its link-local address before installing the
    # default route, otherwise the route can fail with "Network is unreachable".
    $NSENTER -t "$CONTAINER_PID" -n -- ip -6 addr add fe80::2/64 dev "$VETH_OWRT" 2>/dev/null
    V6_DEFAULT_OK=0
    for i in 1 2 3 4 5; do
        if $NSENTER -t "$CONTAINER_PID" -n -- ip -6 route replace default via fe80::1 dev "$VETH_OWRT" onlink 2>/dev/null; then
            V6_DEFAULT_OK=1
            break
        fi
        sleep 1
    done
    [ "$V6_DEFAULT_OK" = "1" ] || log "WARN: could not set container IPv6 default route"
    # netifd has settled by now, so these addresses are no longer flushed.
    if $NSENTER -t "$CONTAINER_PID" -n -- ip link show eth0 >/dev/null 2>&1; then
        $NSENTER -t "$CONTAINER_PID" -n -- ip -6 addr add "$V6_LAN_ADDR/64" dev eth0 2>/dev/null
        $NSENTER -t "$CONTAINER_PID" -n -- ip -6 route replace "$V6_NET" dev eth0 2>/dev/null
        log "IPv6 LAN: $V6_LAN_ADDR/64 on eth0"
    else
        log "WARN: LAN NIC not in container; IPv6 LAN address skipped"
    fi
    # Route the LAN /64 via the container's link-local next hop (fe80::2) so
    # Android does not try to resolve LAN hosts via NDP on veth-host.
    ip -6 route replace "$V6_NET" via fe80::2 dev "$VETH_HOST" onlink table 200 2>/dev/null \
        || log "WARN: could not add IPv6 route table 200"
    ip -6 rule del iif "$RMNET_V6_IF" lookup 200 2>/dev/null
    ip -6 rule add iif "$RMNET_V6_IF" lookup 200 pref 1000

    # Keep container/LAN IPv6 on the 5G link even if Wi-Fi is still the
    # default route (we use Wi-Fi for adb while testing).
    V6_GW=$(ip -6 route show default table "$RMNET_V6_IF" 2>/dev/null | awk '/default/ {for (i=1;i<=NF;i++) if ($i=="via") {print $(i+1); exit}}')
    if [ -n "$V6_GW" ]; then
        ip -6 route replace default via "$V6_GW" dev "$RMNET_V6_IF" table 201 2>/dev/null
        ip -6 rule del from "$V6_NET" lookup 201 2>/dev/null
        ip -6 rule add from "$V6_NET" lookup 201 pref 1001
    fi
    owrt_exec "/etc/init.d/dnsmasq restart" 2>/dev/null
    owrt_exec "/etc/init.d/odhcpd restart" 2>/dev/null
fi

# ------------------------------------------------------------------------------
# Host-to-container routing (always needed for LuCI http://10.200.1.2/ even in
# LAN-only mode without a SIM card) + dedicated IPv4 table/NAT when 5G is up.
# ------------------------------------------------------------------------------
# Keep the veth subnet on-link inside table 100; otherwise locally generated
# replies to the container (source 10.200.1.1) follow the 5G default route.
ip route replace "$HOST_NET" dev "$VETH_HOST" table "$TABLE_ID"
# Host-originated traffic to the container's veth subnet must use the main
# table's on-link route instead of Wi-Fi/5G defaults.  Needed for phone-browser
# LuCI at http://10.200.1.2/ and for host-side SSH to the container.
ip rule del pref 90 2>/dev/null
ip rule add to "$HOST_NET" lookup main pref 90

if [ -n "$RMNET_IF" ]; then
    RMNET_TBL="${RMNET_IF#v4-}"
    RMNET_GW=$(ip route get 8.8.8.8 oif "$RMNET_IF" 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="via") {print $(i+1); exit}}')
    if [ -z "$RMNET_GW" ]; then
        RMNET_GW=$(ip route show table "$RMNET_IF" 2>/dev/null | awk '/^default/ {for (i=1;i<=NF;i++) if ($i=="via") {print $(i+1); exit}}')
    fi
    if [ -z "$RMNET_GW" ]; then
        RMNET_GW=$(ip route show table "$RMNET_TBL" 2>/dev/null | awk '/^default/ {for (i=1;i<=NF;i++) if ($i=="via") {print $(i+1); exit}}')
    fi
    if [ -z "$RMNET_GW" ]; then
        RMNET_GW=$(ip route show default dev "$RMNET_IF" 2>/dev/null | awk '/^default/ {for (i=1;i<=NF;i++) if ($i=="via") {print $(i+1); exit}}')
    fi
    if [ -n "$RMNET_GW" ]; then
        ip route replace default via "$RMNET_GW" dev "$RMNET_IF" table "$TABLE_ID"
    else
        ip route replace default dev "$RMNET_IF" table "$TABLE_ID"
    fi

    ip rule del pref 100 2>/dev/null
    ip rule del pref 101 2>/dev/null
    ip rule add from "$HOST_NET" lookup "$TABLE_ID" pref 100
    ip rule add iif "$RMNET_IF" to "$HOST_NET" lookup main pref 101

    # Host NAT. Stock kernel has no nftables; prefer iptables-legacy.
    IPT="iptables"
    if command -v iptables-legacy >/dev/null 2>&1; then
        IPT="iptables-legacy"
    fi
    if ! $IPT -t nat -L >/dev/null 2>&1; then
        if command -v iptables-legacy >/dev/null 2>&1; then
            IPT="iptables-legacy"
        else
            log "ERROR: no working iptables binary"
            exit 1
        fi
    fi
    log "iptables: $IPT"

    $IPT -t nat -D POSTROUTING -s "$HOST_NET" -o "$RMNET_IF" -j MASQUERADE 2>/dev/null
    $IPT -t nat -I POSTROUTING -s "$HOST_NET" -o "$RMNET_IF" -j MASQUERADE
    $IPT -D FORWARD -i "$VETH_HOST" -o "$RMNET_IF" -j ACCEPT 2>/dev/null
    $IPT -I FORWARD -i "$VETH_HOST" -o "$RMNET_IF" -j ACCEPT
    $IPT -D FORWARD -i "$RMNET_IF" -o "$VETH_HOST" -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null
    $IPT -I FORWARD -i "$RMNET_IF" -o "$VETH_HOST" -m state --state RELATED,ESTABLISHED -j ACCEPT
else
    log "LAN-only mode: skipped 5G WAN routing/NAT until rmnet is active"
fi

# IPv6 NAT66 is deliberately NOT used.
# The phone is a single UE; if the carrier gives a /64, the correct approach is
# NDP proxy / prefix sharing so LAN clients get native addresses.
# See IPV6_NOTES.md.

# Final IPv6 re-assert.  netifd/odhcpd can flush routes and LAN addresses after
# the asynchronous reload above, so put them back once more at the very end.
if [ -n "$V6_NET" ]; then
    ip -6 addr add fe80::1/64 dev "$VETH_HOST" 2>/dev/null
    $NSENTER -t "$CONTAINER_PID" -n -- ip -6 addr add fe80::2/64 dev "$VETH_OWRT" 2>/dev/null
    V6_DEFAULT_OK=0
    for i in 1 2 3 4 5; do
        if $NSENTER -t "$CONTAINER_PID" -n -- ip -6 route replace default via fe80::1 dev "$VETH_OWRT" onlink 2>/dev/null; then
            V6_DEFAULT_OK=1
            break
        fi
        sleep 1
    done
    [ "$V6_DEFAULT_OK" = "1" ] || log "WARN: IPv6 default route still missing"
    if $NSENTER -t "$CONTAINER_PID" -n -- ip link show eth0 >/dev/null 2>&1; then
        $NSENTER -t "$CONTAINER_PID" -n -- ip -6 addr add "$V6_LAN_ADDR/64" dev eth0 2>/dev/null
        $NSENTER -t "$CONTAINER_PID" -n -- ip -6 route replace "$V6_NET" dev eth0 2>/dev/null
    fi
    ip -6 route replace "$V6_NET" via fe80::2 dev "$VETH_HOST" onlink table 200 2>/dev/null
    owrt_exec "/etc/init.d/odhcpd restart" 2>/dev/null
fi

# Final firewall restart once procd/S19firewall and netifd have settled so both
# filter (Allow-Host-UI) and nat (MASQUERADE) tables are guaranteed populated.
owrt_exec "/etc/init.d/firewall restart" >/dev/null 2>&1
if ! owrt_exec "iptables -t nat -S zone_wan_postrouting 2>/dev/null | grep -q MASQUERADE && iptables -S zone_wan_input >/dev/null 2>&1"; then
    sleep 3
    owrt_exec "/etc/init.d/firewall restart" >/dev/null 2>&1
fi
if owrt_exec "iptables -t nat -S zone_wan_postrouting 2>/dev/null | grep -q MASQUERADE && iptables -S zone_wan_input >/dev/null 2>&1"; then
    log "container fw3 filter + NAT active"
else
    log "WARN: container fw3 rules incomplete after firewall restart"
fi

# ------------------------------------------------------------------------------
# Network & USB3 IRQ performance tuning (idempotent).
# Pin the USB3 xHCI IRQ to A78 cpu4 and exempt its GIC hwirq surgically from
# Qualcomm's msm_irqbalance (whose PRIO=1,1,1,1,0,0,0,0 otherwise forces it
# onto little A55 cores; IGNORED_IRQ= takes GIC hwirqs, not Linux virqs), and
# steer RPS/RFS across A78 cpu5,6 so RX/TX softirq never collide on one core.
# Leave r8152 rx-usecs (15) and BQL limit_min (0) intact.
# ------------------------------------------------------------------------------
tune_net_perf() {
    conf_src="/vendor/etc/msm_irqbalance.conf"
    conf_dst="$RUN_DIR/msm_irqbalance.conf"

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
            echo 3 > "$cc/max_cpus" 2>/dev/null
        fi
        if [ -w "$cc/min_cpus" ] && [ "$(cat "$cc/min_cpus" 2>/dev/null)" != "3" ]; then
            echo 3 > "$cc/min_cpus" 2>/dev/null
        fi
        [ "$(cat /sys/devices/system/cpu/cpu4/isolate 2>/dev/null)" = "1" ] && sleep 1
    fi

    for irq in $xhci_virqs; do
        aff_file="/proc/irq/$irq/smp_affinity"
        if [ -w "$aff_file" ] && [ "$(cat "$aff_file" 2>/dev/null)" != "10" ]; then
            echo 10 > "$aff_file" 2>/dev/null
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
            echo "$v" > "$p" 2>/dev/null
        fi
    done

    if [ -d "/sys/class/net/$VETH_HOST/queues/rx-0" ]; then
        q="/sys/class/net/$VETH_HOST/queues/rx-0"
        if [ -w "$q/rps_cpus" ] && [ "$(cat "$q/rps_cpus" 2>/dev/null)" != "60" ]; then
            echo 60 > "$q/rps_cpus" 2>/dev/null
        fi
        if [ -w "$q/rps_flow_cnt" ] && [ "$(cat "$q/rps_flow_cnt" 2>/dev/null)" != "4096" ]; then
            echo 4096 > "$q/rps_flow_cnt" 2>/dev/null
        fi
    fi

    if [ -n "$CONTAINER_PID" ] && [ -d "/proc/$CONTAINER_PID" ]; then
        $NSENTER -t "$CONTAINER_PID" -m -u -n -p -- /system/bin/chroot "$ROOTFS" /bin/sh -c '
            export PATH=/usr/sbin:/usr/bin:/sbin:/bin
            for dev in veth-owrt eth0; do
                q="/sys/class/net/$dev/queues/rx-0"
                [ -d "$q" ] || continue
                if [ -w "$q/rps_cpus" ] && [ "$(cat "$q/rps_cpus" 2>/dev/null)" != "60" ]; then
                    echo 60 > "$q/rps_cpus" 2>/dev/null
                fi
                if [ -w "$q/rps_flow_cnt" ] && [ "$(cat "$q/rps_flow_cnt" 2>/dev/null)" != "4096" ]; then
                    echo 4096 > "$q/rps_flow_cnt" 2>/dev/null
                fi
            done
            if [ -w /proc/sys/net/ipv4/tcp_rmem ]; then
                cur_rmem=$(echo $(cat /proc/sys/net/ipv4/tcp_rmem 2>/dev/null))
                if [ "$cur_rmem" != "4096 131072 524288" ]; then
                    echo "4096 131072 524288" > /proc/sys/net/ipv4/tcp_rmem 2>/dev/null
                fi
            fi
        ' >/dev/null 2>&1
    fi

    log "net-perf: USB3 virq=[${xhci_virqs:-none}] hwirq=[${xhci_hwirqs:-none}]->cpu4(10), RPS=60(cpu5,6), RFS=4096/32768, ct_tcp_rmem=4096/131072/524288"
}

# Final RTC mask: OpenWrt's preinit (and network reload) can mount devtmpfs over
# /dev, so do this only after all init/reload work is finished.
owrt_exec "mount --bind /dev/null /dev/rtc0 2>/dev/null; mount --bind /dev/null /dev/rtc 2>/dev/null"

tune_net_perf

log "OpenWrt started."
log "  LAN: http://192.168.2.1 (Host UI: http://10.200.1.2)"
log "  WAN: ${RMNET_IF:-none (LAN-only; waiting for 5G)} (IPv4)"
log "  IPv6: ${V6_NET:-disabled} (native /64, no NAT66)"
