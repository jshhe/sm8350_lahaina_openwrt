# 构建、刷机、部署与验证

本文档记录当前固件的完整落地流程：**自定义 KABI 安全内核 → 刷入 boot → 部署 OpenWrt 21.02.7 容器 → 网络/自启 → 验证**。

> **当前基线（2026-12-29）**
> - Android：OOS/ColorOS 14 `LE2120_14.0.0.1901`，Magisk 31.1（`31.1:MAGISK:R`），保留原厂全核全频（`online=0-7`）与正常充电策略
> - 内核：`5.4.254-qgki-gd2a1055adeb0`（`#1 SMP PREEMPT Mon Dec 28 13:22:48 UTC 2026`），GitHub Actions build `52303125614`（run9），**纯净 OnePlus 原厂树**（已移除 `fix_oplus_warp_probe.patch`）+ 内置 **`r8152 v2.22.1-fix2`**（LPM 拦截 / 32-bit xHCI SG DMA 保护 / TX+RX+Intr 统一 `-EPROTO` 自愈）
> - KABI：1,607 / 1,607 符号 CRC 匹配（开机实载 61 个原厂模块，`fps_hal=running`）
> - OpenWrt：21.02.7 `armvirt/64`（`fw3` + `iptables-legacy`）
> - 网络性能：`tune_net_perf()`（USB3 GICv3 hwirq 精准豁免 `msm_irqbalance` + A78 `core_ctl` 防隔离 + IRQ→`cpu4` + RPS/RFS `cpu5,6` + 容器 `tcp_rmem`），60s 全双工实测 **1,765 Mbps 均速 / 峰值 1,804 Mbps**、**0.0000% IRQ 漂移**、满载 ping `5–8 ms`（均值 `6 ms`）
> - `Image`：48,417,280 字节，SHA256 `abd8bab4753fc8bb82964b23aad54c82bf127fc3f6581e73ab7f8ce37ab5c9ca`
> - 当前 boot：`artifacts/kernel_run9/new-boot-custom-v7-magisk31.1.img`（201,326,592 字节，SHA256 `4fe194accf6400497ab8041543888f3771bca5a62de3aed0f5f57f6f4c650efa`）
>
> 旧的“原厂内核 + r8152 Magisk 模块”路线仅作为**零刷机兜底/回滚参考**，不再是主路线。

---

## 1. 构建产物

| 产物 | 说明 |
| :--- | :--- |
| `AnyKernel3-OnePlus9Pro-OpenWrt-5.4.zip` | 给 Kernel Flasher 用；保留当前 boot 的 ramdisk（含 Magisk） |
| `Image` | 裸内核，48,417,280 字节（SHA256 `abd8bab4…7ab5c9ca`）；**不能直接 fastboot 刷** |
| `Module.symvers` | 本次构建的导出符号 CRC，用于 KABI 审计与新固件对比 |
| `artifacts/kernel_run9/new-boot-custom-v7-magisk31.1.img` | 本地打包好的完整 boot（Magisk 31.1 ramdisk + Run #9 内核，201,326,592 字节），可直接刷 `boot_a` |
| `r8152_2p5g.ko` | 原厂内核兜底模块（由 `build_kernel.yml` 同步产出，当前已不使用） |
| `r8152-2.5G-Magisk-Module.zip` | 原厂内核 + Magisk 的免刷机方案（由 `build_kernel.yml` 同步产出，备用） |
| `stock-config-used.txt` | 本次实际使用的内核配置 |

关键事实：

| 项目 | 值 |
| :--- | :--- |
| 源码 | OnePlusOSS `oneplus/sm8350_u_14.0.0_oneplus9`（Linux 5.4.254） |
| 配置基线 | 从官方 `LE2120_14.0.0.1901` 的 `boot.img` 提取的真实运行配置 |
| 编译器 | Android Clang 11.0.2 `r383902b1` + GCC 4.9 交叉工具链 |
| 2.5G/1G 驱动 | Realtek `r8152` `v2.22.1-fix2`，内置（`CONFIG_USB_RTL8152=y`） |
| localversion | `-qgki-gd2a1055adeb0`，与原厂模块 vermagic 对齐 |
| 重定位格式 | `CONFIG_RELR=n`（保持原厂 RELA） |
| KABI 闸门 | 1,607 个符号，99 个原厂模块，100% 匹配才允许打包 |

---

## 2. 内核配置：为什么这样选

### 2.1 硬约束：KABI

手机里有 99 个预编译厂商模块（`vendor_dlkm`、`vendor_boot` 等），它们用 `__versions` 记录每个导出符号的 CRC。内核只要改动结构体布局或导出符号集合，CRC 就会变化，模块会报：

```text
disagrees about version of symbol ...
Unknown symbol ...
```

因此本项目把 **1,607 个符号 CRC** 作为硬闸门。`scripts/verify_kabi_crc.py` 在 GitHub Actions 里执行，任何缺失/不匹配都会让构建失败。

黄金表：`configs/phone_kabi_crc.json`。

### 2.2 开启的选项（KABI 安全）

```text
CONFIG_NAMESPACES=y
CONFIG_UTS_NS=y
CONFIG_PID_NS=y            # 容器内 procd 当 PID 1
CONFIG_NET_NS=y            # 已有
CONFIG_DEVTMPFS=y          # 容器 /dev
CONFIG_MACVLAN=y           # 备用网络方案
CONFIG_VETH=y              # 已有
CONFIG_BRIDGE=y            # 已有
CONFIG_TUN=y               # Clash TUN 等
CONFIG_OVERLAY_FS=y        # 已有
CONFIG_IP_NF_IPTABLES=y
CONFIG_IP_NF_NAT=y
CONFIG_IP_NF_TARGET_MASQUERADE=y
CONFIG_IP6_NF_IPTABLES=y
CONFIG_IP6_NF_NAT=y        # 开启但当前不用于 NAT66
CONFIG_NETFILTER_XT_TARGET_TPROXY=y
CONFIG_NETFILTER_XT_MATCH_SOCKET=y
CONFIG_USB_RTL8152=y       # 内置 2.5G
CONFIG_USB_NET_CDC_NCM=y
CONFIG_USB_NET_AQC111=y
CONFIG_USB_NET_AX88179_178A=y
CONFIG_OPLUS_FINGERPRINT*=y
```

### 2.3 保持关闭的选项（会动 ABI / 当前不需要）

| 选项 | 状态 | 原因 |
| :--- | :---: | :--- |
| `CONFIG_NF_TABLES` | ❌ | 会改动 netfilter 相关结构，且 21.02 用 `fw3` 不需要 |
| `CONFIG_BRIDGE_NETFILTER` | ❌ | 改动 `sk_buff` / bridge 结构，KABI 风险 |
| `CONFIG_VLAN_8021Q` | ❌ | 当前不用 VLAN，避免结构体变化 |
| `CONFIG_SYSVIPC` | ❌ | 会引入 `IPC_NS` 相关布局变化 |
| `CONFIG_USER_NS` | ❌ | 不需要，且增加攻击面 |
| `CONFIG_RELR` | ❌ | 原厂用 RELA，开了会导致模块重定位不兼容 |

> `CONFIG_IP6_NF_NAT=y` 只是保留了能力；当前 IPv6 方案是原生 `/64` 共享，**没有 NAT66**。

### 2.4 原厂内核 vs 自定义内核

| 能力 | 原厂 | 自定义 |
| :--- | :---: | :---: |
| `PID_NS` | ❌ | ✅ |
| `DEVTMPFS` | ❌ | ✅ |
| `MACVLAN` | ❌ | ✅ |
| `IP6_NF_NAT` | ❌ | ✅（未使用） |
| 原生 IPv6 `/64` | ✅ | ✅ |
| RTL8156 2.5G / RTL8153B 1G | ❌（旧 r8152） | ✅ 内置 `v2.22.1-fix2`（LPM/SG DMA/`-EPROTO` 自愈） |
| OPlus 指纹驱动 | ✅（旧命名） | ✅（`OPLUS_*` 命名） |
| `NF_TABLES` / `fw4` | ❌ | ❌ |
| KABI 兼容原厂模块 | — | ✅ 1,607/1,607 |

> **`r8152 v2.22.1-fix2` 0-KABI 稳定性修复说明（仅改 `drivers/r8152/r8152.c`，不碰 OnePlus 原厂内核源码）**：
> 1. **遵守 `USB_QUIRK_NO_LPM` / `!lpm_capable`**：在 `r8153_u1u2en()`、`r8153b_u1u2en()`、`r8153_u2p3en()`、`r8157_u2p3en()` 中强制清零硬件 LPM 位，避免网卡在宿主禁 LPM 时单方面进 U1/U2 导致 Bulk/EP0 锁死 `-71`；
> 2. **保护 32-bit DMA / Linux `<5.8` `xhci_align_td()`**：OnePlus 5.4 `drivers/usb/host/xhci-ring.c` 的 `xhci_align_td()` 使用 `hcd->self.controller`（平台 `xhci-plat` 未设 `dma_mask`，按 32-bit 处理）映射 TD bounce buffer，在 8 GB RAM + `swiotlb=0` 下开启 USB SG 必报 `Cannot do DMA`。`rtl_hc_support_sg()` 检测到 `hc_dev` 或 `sysdev` 缺少 `>32-bit` DMA mask 即返回 `-EOPNOTSUPP`，开机默认 `sg_en=disable` 走线性 TX 聚合，0 次 DMA 报错；
> 3. **全端点 `-EPROTO (-71)` 单次防重入自愈**：通过私有 `EPROTO_RESET_QUEUED` 标志与 `rtl_queue_eproto_reset()`，在 TX（连续 8 次）、RX（连续 16 次）或 Intr（`-EPROTO`）触发链路僵死时自动 `usb_queue_reset_device()`（150 ms–2 秒恢复，消除 RX 1,621 URBs/s 静默死循环），并将 `ocp_*()` 的 `WARN_ON_ONCE` 收敛为仅拦截短读写，复位零堆栈刷屏。
>
> 注：因已换用原生握手 USB-PD 3.0 标准的拓展坞，Run #6 的非 PD 坞临时补丁 `fix_oplus_warp_probe.patch` 已于 Run #7 干净移除，原厂快充探测链完全回归原样。

---

## 3. 云端构建

GitHub Actions → **Build OnePlus 9 Pro 5.4 Kernel (OpenWrt + RTL8156B)** → **Run workflow**。

工作流会：

1. 下载 Clang `r383902b1` + GCC 4.9 工具链；
2. 克隆 OnePlusOSS 内核与 `modules_and_devicetree`，覆盖 `vendor` / `techpack` / `device`；
3. 用 `drivers/r8152/`（`v2.22.1-fix2`）替换内核里的旧 `r8152.c`（不对 OnePlus 原厂内核源码施加额外补丁）；
4. 以 `configs/stock_le2120_1901.config` 为基线，打开第 2 节的选项；
5. 强制检查关键 `CONFIG_*`，缺一个就失败；
6. 编译 `Image`；
7. **执行 KABI CRC 校验**，失败即终止；
8. 额外编译 `r8152_2p5g.ko` 兜底模块；
9. 打包 AnyKernel3 与 Magisk 模块。

必须看到：

```text
KABI check: vmlinux exports=..., required by phone modules=1607
  matched   : 1607/1607
  missing   : 0
  mismatched: 0
SUCCESS: 100% KABI CRC match with all 99 stock phone modules!
```

产物在 Actions 运行页最下方 **Artifacts**。

---

## 4. 刷入自定义内核

### 4.1 推荐：Kernel Flasher + AnyKernel3

1. 把 `AnyKernel3-OnePlus9Pro-OpenWrt-5.4.zip` 传到手机；
2. 打开 **Kernel Flasher**；
3. 选择 zip → 刷入 → 重启。

AnyKernel3 会：

- 识别 A/B 槽位（`IS_SLOT_DEVICE=1`）；
- `dump_boot` 解包当前 boot；
- 只替换 kernel；
- `write_boot` 重新打包并写回。

**它保留原 boot 的 ramdisk，所以 Magisk 不会掉。**

### 4.2 直接 fastboot 刷完整 boot

如果已经有打包好的 `new-boot-custom-v7-magisk31.1.img`（Magisk ramdisk + 自定义内核）：

```powershell
$fb = ".tmp\platform-tools-34\platform-tools\fastboot.exe"
& $fb getvar current-slot
& $fb flash boot_a artifacts\kernel_run9\new-boot-custom-v7-magisk31.1.img
& $fb reboot
```

> **不要** `fastboot flash boot Image`：`Image` 只是裸内核，不是 boot 镜像。
> **不要** `fastboot flash boot AnyKernel3-*.zip`：zip 不是分区镜像。

### 4.3 刷完验证

```bash
adb shell uname -a
# 期望：Linux localhost 5.4.254-qgki-gd2a1055adeb0 #1 SMP PREEMPT Mon Dec 28 13:22:48 UTC 2026 aarch64 Toybox

adb shell su -c "lsmod | wc -l"
# 期望：62（61 个已加载原厂模块 + 表头）

adb shell su -c "dmesg | grep -i r8152"
# 期望：r8152 3-1:1.0 eth0: v2.22.1-fix2 (2026/06/03)
adb shell su -c "grep r8152 /proc/kallsyms | head"
adb shell su -c "lsusb"
adb shell su -c "ip -br link"

# PID namespace
adb shell su -c "/data/adb/magisk/busybox unshare -p -f sh -c 'echo pid_inside_ns=\$\$'"
# 期望：pid_inside_ns=1

# 指纹
adb shell getprop init.svc.fps_hal
# 期望：running
adb shell dumpsys fingerprint | head -20
adb shell ls -l /dev/goodix_fp
```

插上 USB 网卡后，`ip -br link` 应出现 `eth0`，`dmesg` 应打印 `v2.22.1-fix2 (2026/06/03)`，容器内 `cat /sys/class/net/eth0/rtl_adv/sg_en` 默认为 `disable`。

---

## 5. 原厂内核兜底（可选，非当前路线）

如果只想零刷机验证，可用原厂内核 + `r8152-2.5G-Magisk-Module.zip`：

1. GitHub Actions → **Build OnePlus 9 Pro 5.4 Kernel (OpenWrt + RTL8156B)**（`.github/workflows/build_kernel.yml` 会同步产出 `r8152_2p5g.ko` 与 `r8152-2.5G-Magisk-Module.zip`）；
2. 下载 zip → Magisk App → 模块 → 从本地安装；
3. 重启，检查 `lsmod | grep r8152`。

模块里的驱动名是 `r8152_2p5g`，避免和原厂内置 `r8152` 冲突。

限制：

- 原厂内核没有 `PID_NS`，`procd` 不能安全当 PID 1；只能做降级的 mount/net/UTS chroot，或者用别的 init；
- 原厂内核没有 `DEVTMPFS`，需要 bind-mount `/dev`；
- 仍然没有 `NF_TABLES`，只能用 21.02 `fw3`；
- 模块依赖 vermagic / 符号 CRC 完全匹配，`insmod` 报 `disagrees about version of symbol` 就说明不匹配。

当前手机已改用内置 `r8152` 的自定义内核，Magisk 模块已卸载。

---

## 6. 部署 OpenWrt

### 6.1 选择 rootfs

| rootfs | 防火墙 | 状态 |
| :--- | :--- | :--- |
| `openwrt-21.02.7-armvirt-64-default-rootfs.tar.gz` | `fw3` + `iptables-legacy` | ✅ **当前使用** |
| `openwrt-22.03.7-armvirt-64-default-rootfs.tar.gz` | `fw4` + nftables | ❌ 内核无 `NF_TABLES`，默认不可用 |
| `openwrt-23.05.5-armsr-armv8-rootfs.tar.gz` | `fw4` + nftables | ⚠️ 需禁用 `fw4` 并改用 `option device`，未正式采用 |
| OpenWrt 24.10+ | `fw4` + `apk` | ⚠️ 需改包管理，未验证 |

> 22.03+ 不是“内核版本不兼容”，而是 **默认防火墙栈不兼容**。要上 23.05，必须 `fw4` 不启动，LAN 侧防火墙/NAT 继续由宿主或 iptables 承担。

### 6.2 推送到手机

`/data/openwrt` 是 root 目录，不能直接 `adb push`；先推到 `/data/local/tmp`，再用 `su` 归位。

```powershell
# 1) 推送到临时目录
adb push openwrt_rootfs\openwrt-21.02.7-armvirt-64-default-rootfs.tar.gz /data/local/tmp/
adb push scripts\03_setup_openwrt_rootfs.sh /data/local/tmp/03_setup_openwrt_rootfs.sh
adb push scripts\04_start_openwrt_and_network.sh /data/local/tmp/04_start_openwrt_and_network.sh
adb push scripts\05_headless_power_control.sh /data/local/tmp/05_headless_power_control.sh
adb push service_openwrt_autorun.sh /data/local/tmp/service_openwrt_autorun.sh

# 2) 归位到唯一目录
adb shell su -c "mkdir -p /data/openwrt/scripts /data/openwrt/packages /data/openwrt/images /data/openwrt/run /data/openwrt/logs"
adb shell su -c "mv /data/local/tmp/openwrt-21.02.7-armvirt-64-default-rootfs.tar.gz /data/openwrt/images/"
adb shell su -c "mv /data/local/tmp/03_setup_openwrt_rootfs.sh /data/openwrt/scripts/"
adb shell su -c "mv /data/local/tmp/04_start_openwrt_and_network.sh /data/openwrt/scripts/"
adb shell su -c "mv /data/local/tmp/05_headless_power_control.sh /data/openwrt/scripts/"
adb shell su -c "mv /data/local/tmp/service_openwrt_autorun.sh /data/openwrt/scripts/"
adb shell su -c "chmod 755 /data/openwrt/scripts/*.sh"

# 3) 唯一 Magisk 入口（必须清掉 Magisk BusyBox ash 的 ASH_STANDALONE，交给 /system/bin/sh）
adb shell su -c "printf '#!/system/bin/sh\nunset ASH_STANDALONE\nexec /system/bin/sh /data/openwrt/scripts/service_openwrt_autorun.sh\n' > /data/adb/service.d/00_openwrt.sh"
adb shell su -c "chmod 755 /data/adb/service.d/00_openwrt.sh"
```

### 6.3 部署 rootfs

```bash
adb shell su -c "sh /data/openwrt/scripts/03_setup_openwrt_rootfs.sh"
```

`03` 会：

- 解压到 `/data/openwrt/rootfs`（**会先清空该目录**，升级前备份 `/etc/config` 和 `packages/`）；
- 自动识别 21.02 / 23.05，选择 `option ifname` 或 `option device`；
- 写入 `lan`（`192.168.2.1/24`）、`wan`（`10.200.1.2/30`，网关 `10.200.1.1`）；
- 写入 `firewall`（LAN→WAN 转发 + masq）和 `dhcp`（含 `config dnsmasq`、`odhcpd` RA）；
- 添加 `Allow-Host-UI` 规则：只允许 `10.200.1.1` 访问容器 80/443；
- 把 `uhttpd.rfc1918_filter` 设为 `0`，否则宿主从 veth 访问会被当公网地址拒绝；
- 用假 `modprobe` 绕过 OpenWrt 的 kmod 依赖（驱动已编进内核）；
- 修补 dropbear init 的 `mktemp -d` 缺陷（否则会 `mv /* /etc/dropbear` 搬空 rootfs）；
- **禁用容器 RTC/NTP 时间处理**：删除 `sysfixtime` / `sysntpd` 的 rc 链接，替换 `sysfixtime` 为 no-op，注释 `hwclock --systz`，关闭容器 NTP client。Android 拥有系统时钟，容器绝不能读写 `/dev/rtc0`。

### 6.4 启动容器与网络

```bash
adb shell su -c "sh /data/openwrt/scripts/04_start_openwrt_and_network.sh"
```

`04` 会：

1. 校验 `PID_NS`，没有就直接拒绝启动（避免 `procd` 在宿主 PID namespace 里当前 PID 1）；
2. `unshare -m -u -n -p -f`，`chroot` 到 `/data/openwrt/rootfs`，启动 `/sbin/init`；
3. bind-mount `/dev`、`/dev/pts`、`/sys`，挂载独立 `/proc`；
4. 把 USB 网卡（`eth0` / `usb0` / `eth1`）移进容器 netns，改名为 `eth0`；
5. 创建 `veth-host` ↔ `veth-owrt`，配置 `10.200.1.1/30` ↔ `10.200.1.2/30`；
6. 容器默认路由 `via 10.200.1.1`；
7. 宿主开启 `ip_forward` / IPv6 forwarding，关闭相关 `rp_filter`；
8. 宿主 `iptables` MASQUERADE + FORWARD；
9. 建 IPv4 表 100：

```text
default via <5G网关> dev <rmnet>        # 5G 默认
10.200.1.0/30 dev veth-host            # 直连，必须存在
```

10. 策略路由：

```text
90:  to 10.200.1.0/30 lookup main      # 宿主访问容器（LuCI/SSH）
100: from 10.200.1.0/30 lookup 100     # 容器出站走 5G
101: iif <rmnet> to 10.200.1.0/30 lookup main   # 回程
```

11. IPv6：
    - 从 `rmnet` 读取全局 `/64`；
    - 容器 `eth0` 配 `::1/64`；
    - `veth-host` `fe80::1`，`veth-owrt` `fe80::2`，容器默认 `via fe80::1 dev veth-owrt onlink`；
    - 宿主 table 200：`<prefix>/64 via fe80::2 dev veth-host onlink`（必须指定 `via fe80::2`，避免 Android 在 `veth-host` 上对 LAN 客户端发 NDP 解析失败）；rule `iif <rmnet> lookup 200 pref 1000`；
    - 宿主 table 201：5G IPv6 默认；rule `from <prefix> lookup 201 pref 1001`；
    - 容器内 `odhcpd` 发 RA，客户端 SLAAC。
12. 在 `netifd` / IPv6 全部稳定后，于 `04` 末尾重启 `/etc/init.d/firewall` 并校验 `zone_wan_postrouting`（`MASQUERADE`）与 `zone_wan_input`（`Allow-Host-UI`），不完整则重试一次。
13. 调用幂等 `tune_net_perf()` 完成 USB3 中断与双向千兆网络调优：
    - 从 `/proc/interrupts`（`xhci-hcd:usb|dwc3`）动态提取 USB3 xHCI `virq` 与 GICv3 `hwirq`（不硬编码中断号）；
    - 仅在配置缺项时将 `hwirq` 追加到 `/data/openwrt/run/msm_irqbalance.conf`，赋予 `u:object_r:vendor_configs_file:s0` SELinux 标签，经 `/proc/mounts` 防叠加检查后 bind-mount 到 `/vendor/etc/msm_irqbalance.conf` 并重启 `vendor.msm_irqbalance`；
    - 设置 `/sys/devices/system/cpu/cpu4/core_ctl/{max_cpus,min_cpus}=3` 解除 ColorOS 熄屏对 A78 核群的隔离，并将 USB3 xHCI `virq` 绑核至 A78 `cpu4`（`smp_affinity=10`）；
    - 在 `veth-host`、容器 `veth-owrt` 与容器 `eth0` 上启用 RPS/RFS（`rps_cpus=60` 指向 A78 `cpu5,6`，`rps_flow_cnt=4096`，`rps_sock_flow_entries=32768`，`flow_limit_cpu_bitmap=60`，`netdev_budget=600`，`netdev_max_backlog=2000`）；
    - 仅在容器 netns 内设置 `net.ipv4.tcp_rmem="4096 131072 524288"`（保持 Android 宿主 5G WAN 的 `524288 1048576 8808040` 不变），消除千兆 LAN 40–55 ms bufferbloat；保持 `ethtool -C eth0 rx-usecs=15` 与 BQL `limit_min=0` 不变。

补充的可靠性措施：

- **三层清除 Magisk `ASH_STANDALONE=1`**：`00_openwrt.sh`、`service_openwrt_autorun.sh`、`04_start_openwrt_and_network.sh` 入口均 `unset ASH_STANDALONE` 并重执 `/system/bin/sh`（mksh），防止 Magisk BusyBox ash 独立模式忽略 `PATH` 导致 BusyBox `ip`/`ps` 失效；
- 启动前按 `/proc/<pid>/root` 清理整个容器进程树（若仍有 `procd` 残留则走全 `/proc` 回退清理），避免失败启动泄漏 PID/netns；
- `04` 用目录锁串行化（带 `/proc/<pid>/cmdline` 校验与信号清理），autorun 与手动执行不会并发创建 veth，也不会留下僵尸锁；
- 严格用 `pgrep -P "$UNSHARE_PID"`（回退 `ps -A -o PID,PPID`）定位新容器 init PID，绝不回退匹配任意 rootfs 进程；
- veth 用 toybox `ip link add name ... peer name ...`，并校验 peer 存在；
- 支持 **无 SIM 卡 / 无 5G 时直接以 LAN-only 模式启动**（保留 `pref 90` 使手机浏览器可直连 `http://10.200.1.2/`，LAN 口 `192.168.2.1/24` 与 DHCP 立即可用）；后续插卡或 5G 恢复后，看门狗每 5 秒自动执行 `ensure_wan()` + `ensure_wan_v6()` 接管 IPv4（兼容 CLAT `v4-rmnet*`）与原生 IPv6 `/64`；
- 容器 init 与 reload 全部完成后把 `/dev/rtc0` / `/dev/rtc` 覆盖成 `/dev/null`；
- 找 5G 接口用 `ip -4 route show table all`，不依赖 Wi-Fi 可能占据的系统默认路由。

> 时钟细节见 [`TIME_NOTES.md`](TIME_NOTES.md)。

### 6.5 开机自启

唯一入口：

```text
/data/adb/service.d/00_openwrt.sh
```

内容（必须先 `unset ASH_STANDALONE`，再由 `/system/bin/sh` 启动）：

```sh
#!/system/bin/sh
unset ASH_STANDALONE
exec /system/bin/sh /data/openwrt/scripts/service_openwrt_autorun.sh
```

自启脚本会：

1. 单例 PID 锁（`/data/openwrt/run/autorun.pid`）防重复启动；先等 `sys.boot_completed=1`（最多 180 秒）再启动 OpenWrt 容器，避免开机早期触发 Magisk 安全模式（系统保持原厂全核在线与正常充电策略）；
2. 探测 SIM 状态（`gsm.sim.state`）：有卡时等 5G 活跃路由（最多 180 秒）；无卡时立即跳过等待进入 **LAN-only 启动**；
3. 容器未运行时先短等 USB 网卡（`eth0`/`usb0`/`eth1`，最多 20 秒，由标准 USB-PD 扩展坞原生握手 USB 3.0；若容器已在运行则跳过等待，避免热重启自启脚本卡顿），再以 `/system/bin/sh` 执行 `04`；
4. 首次启动或跳过后执行 `ensure_wan` 与 `tune_net_perf()`；
5. **快速 5 秒看门狗 + 30 秒周期检查（每第 6 拍）**：
   - 每 **5 秒**：
     - 检查容器存活，挂了立即重跑 `04`；
     - 检测到宿主出现 USB 网卡（`host_has_lan`）时，优先调用 **`attach_lan_inplace()` 原地热挂**：直接把网卡移入运行中容器 netns（不重启 `procd`、不断 `10.200.1.2`），配置 `eth0` IPv4 + 重配运营商原生 IPv6 `/64` + 宿主 `table 200`（`via fe80::2 onlink`）+ 重启 `dnsmasq`/`odhcpd` + 校验 `fw3` + 调用 `tune_net_perf()`；仅在原地热挂失败时回退完整 `04` 重启；
     - 若尚未接管 5G WAN（如无卡开机后插卡），每 5 秒轮询 `find_rmnet_wan()`，发现 5G 立即调用 `ensure_wan()` + `ensure_wan_v6()` 自动接管；
   - 每 **30 秒（第 6 拍）**：
     - `ensure_wan()` + `ensure_wan_v6()`：重断言 `ip_forward` / IPv6 forwarding、table 100/200/201、rule 90/100/101/1000/1001，以及宿主 `iptables` `MASQUERADE` / `FORWARD` 规则（自动刷新 5G 重拨后的 IPv6 前缀）；
     - 调用 `tune_net_perf()` 幂等巡检 USB3 IRQ 绑核、A78 `core_ctl` 防隔离、RPS/RFS 与容器 `tcp_rmem`（无变更时不重启 `vendor.msm_irqbalance`，零日志刷屏）；
     - 调用 `ensure_container_fw()` 校验并自愈容器 `fw3`（`zone_wan_postrouting` `MASQUERADE` 与 `zone_wan_input`），**LAN 与 LAN-only/WAN-only 全模式均执行**。

临时禁用自启（不删入口）：

```bash
adb shell su -c "touch /data/openwrt/disable_autorun"
```

恢复：

```bash
adb shell su -c "rm -f /data/openwrt/disable_autorun"
```

### 6.6 访问地址

| 来源 | 地址 |
| :--- | :--- |
| 电脑接 USB 网卡（LAN） | `http://192.168.2.1/` |
| 手机浏览器（veth WAN） | `http://10.200.1.2/` |
| SSH（LAN） | `ssh root@192.168.2.1` |

> 容器的 `localhost` 和 Android 的 `localhost` 不是同一个 netns；手机浏览器不能用 `localhost:443`。

---

## 7. 验证清单

### 7.1 宿主

```bash
adb shell su -c "cat /proc/sys/net/ipv4/ip_forward"          # 1
adb shell su -c "ip rule | head -8"                          # 90/100/101
adb shell su -c "ip route show table 100"                    # 5G default + veth link
adb shell su -c "ip -6 rule | head -8"                       # pref 1000/1001
adb shell su -c "ip -6 route show table 200"                 # via fe80::2 dev veth-host onlink
adb shell su -c "iptables -t nat -S POSTROUTING | grep 10.200.1"
adb shell su -c "cat /sys/devices/platform/soc/a600000.ssusb/mode"
adb shell su -c "cat /sys/class/typec/port0/power_role /sys/class/typec/port0/data_role"
```

### 7.2 容器

```bash
P=$(cat /data/openwrt/run/container.pid)
BB=/data/adb/magisk/busybox
$BB nsenter -t "$P" -m -u -n -p -- /system/bin/chroot /data/openwrt/rootfs /bin/sh -c '
  export PATH=/usr/sbin:/usr/bin:/sbin:/bin
  ps | head
  ip -4 addr show eth0
  ip -4 addr show veth-owrt
  ip -6 addr show eth0
  ip route
  ip -6 route
  ping -c 2 223.5.5.5
'
```

### 7.3 宿主导航到 LuCI

```bash
/data/adb/magisk/busybox wget -O - http://10.200.1.2/ | head
```

应返回 200 和跳转到 `cgi-bin/luci/` 的页面。

### 7.4 生产环境 USB 3.0（5000 Mbps）验证指南

判断 USB 网卡是否真正以 **USB 3.0 SuperSpeed（5000 Mbps）** 协商的**权威检查项**：

1. `/sys/bus/usb/devices/3-[1-9]*/speed` = **`5000`**（Mbps，挂在 `usb3` 总线）且 `version` = `3.00` / `3.20`；若被降级到 USB 2.0，设备会出现在 `2-1`，`speed` = **`480`**；
2. 容器内 `ethtool -i eth0` 显示 **`v2.22.1-fix2 (2026/06/03)`** 且 `/sys/class/net/eth0/rtl_adv/sg_en` = **`disable`**；
3. 标准 USB-PD 拓展坞下 `power_role` 包含 `[sink]`、`data_role` 包含 `[host]`，24/7 长期部署推荐配 **5V 固定供电充电头**（`usb/voltage_now` 约 `5040000` uV，避免 9V PD DC-DC 纹波串扰 USB 3.0）。

> **不要用以下两个指标误判 USB 3.0**：
> - `/sys/devices/platform/soc/a600000.ssusb/speed` 输出 `super-speed` 只代表控制器**最大硬件能力**，即使外设掉到 USB 2.0 它也依然显示 `super-speed`；
> - `eth0` 的 RJ45 链路速率（`1000` / `2500` Mbps）只代表网线/交换机侧协商速率，**不能证明 USB 总线跑在 5000 Mbps**。

一行核验命令：

```bash
adb shell su -c 'for d in /sys/bus/usb/devices/[23]-[1-9]*; do [ -f "$d/idVendor" ] && echo "$(basename $d) $(cat $d/idVendor):$(cat $d/idProduct) bcd=$(cat $d/bcdDevice) speed=$(cat $d/speed)Mbps usb=$(cat $d/version | tr -d " ") quirks=$(cat $d/quirks) $(cat $d/product 2>/dev/null)"; done; echo "mode=$(cat /sys/devices/platform/soc/a600000.ssusb/mode) power=$(cat /sys/class/typec/port0/power_role) data=$(cat /sys/class/typec/port0/data_role) usb_volt=$(cat /sys/class/power_supply/usb/voltage_now 2>/dev/null)"'
```

### 7.5 双向千兆网络与 USB3 IRQ 调优核验

```bash
# 1) msm_irqbalance 状态、单次 bind-mount、SELinux 上下文与豁免 hwirq
adb shell su -c 'echo "svc=$(getprop init.svc.vendor.msm_irqbalance) mounts=$(grep -c msm_irqbalance.conf /proc/mounts)"; ls -Z /vendor/etc/msm_irqbalance.conf; grep IGNORED_IRQ /vendor/etc/msm_irqbalance.conf'

# 2) A78 core_ctl 防隔离、USB3 xHCI IRQ 绑核与主机 sysctl
adb shell su -c 'echo "online=$(cat /sys/devices/system/cpu/online) core_ctl=$(cat /sys/devices/system/cpu/cpu4/core_ctl/min_cpus)/$(cat /sys/devices/system/cpu/cpu4/core_ctl/max_cpus)"; for irq in $(awk -F: "/xhci-hcd:usb|dwc3/{gsub(/[ \t]/,\"\",\$1); print \$1}" /proc/interrupts); do echo "irq=$irq aff=$(cat /proc/irq/$irq/smp_affinity) eff=$(cat /proc/irq/$irq/effective_affinity)"; done; echo "host_rmem=$(cat /proc/sys/net/ipv4/tcp_rmem) rps_sock=$(cat /proc/sys/net/core/rps_sock_flow_entries) flow_bmp=$(cat /proc/sys/net/core/flow_limit_cpu_bitmap) veth_rps=$(cat /sys/class/net/veth-host/queues/rx-0/rps_cpus)/$(cat /sys/class/net/veth-host/queues/rx-0/rps_flow_cnt)"'

# 3) 容器侧 RPS/RFS、tcp_rmem、ethtool -C 与 BQL
adb shell su -c 'P=$(cat /data/openwrt/run/container.pid); /data/adb/magisk/busybox nsenter -t "$P" -m -u -n -p -- /system/bin/chroot /data/openwrt/rootfs /bin/sh -c "export PATH=/usr/sbin:/usr/bin:/sbin:/bin; echo container_rmem=$(cat /proc/sys/net/ipv4/tcp_rmem); for d in veth-owrt eth0; do echo $d=$(cat /sys/class/net/$d/queues/rx-0/rps_cpus)/$(cat /sys/class/net/$d/queues/rx-0/rps_flow_cnt); done; ethtool -c eth0 | grep rx-usecs; echo bql_min=$(cat /sys/class/net/eth0/queues/tx-0/byte_queue_limits/limit_min)"'
```

期望：`svc=running`、`mounts=1`、`u:object_r:vendor_configs_file:s0`、`online=0-7`、`core_ctl=3/3`、`aff=10 eff=10`、`host_rmem=524288 1048576 8808040`、`container_rmem=4096 131072 524288`、`veth-host`/`veth-owrt`/`eth0` 均为 `60/4096`、`rx-usecs: 15`、`bql_min=0`。

---

## 8. 实测缺陷与修复

| 现象 | 根因 | 修复 |
| :--- | :--- | :--- |
| 容器启动后 rootfs 被搬空 | BusyBox `mktemp -d` 无模板，`tdir` 为空，dropbear init 执行 `mv /* /etc/dropbear` | `03` 强制 `mktemp -d /tmp/dropbear.XXXXXX` 并给 `mv` 加保护 |
| dnsmasq 不启动 | `/etc/config/dhcp` 只有 `config dhcp`，缺 `config dnsmasq` | `03` 补全 dnsmasq 全局段 |
| IPv6 LAN 地址刚加就被刷掉 | `network reload` 异步执行，随后 flush | `04` 等 netifd 稳定后再加地址，并 `sleep 2` |
| `ip addr replace` 报错 | Android toybox `ip` 不支持 `replace` | 改用 `ip addr add` |
| 重启容器时找不到 eth0 | 旧容器还持有 netns，探测过早 | 先停旧容器，再重新探测网卡 |
| `ip_forward` 被重置 | Android netd 在网络变化时重置 | 自启看门狗每 30 秒重新断言 |
| 宿主能 ping 容器但 TCP 不通 | table 100 缺 `10.200.1.0/30 dev veth-host` 直连路由 | `04` 显式添加 |
| 宿主访问 `10.200.1.2` 走 5G | 默认路由优先，`from 10.200.1.0/30` 规则匹配不到宿主自身流量 | 增加 `ip rule add to 10.200.1.0/30 lookup main pref 90` |
| 手机浏览器打不开 LuCI | uhttpd 的 RFC1918 过滤把 veth 私网当公网拒绝 | `rfc1918_filter=0` + 仅允许 `10.200.1.1` 的防火墙规则 |
| LuCI 中文装不上 | opkg 索引架构文件名不匹配 | 手工安装 `luci-base` / `luci-i18n-*-zh-cn`，设置 `luci.main.lang=zh-cn` |
| 开机“设备内部出现问题” | 内核缺 `CONFIG_OPLUS_FINGERPRINT*`，`fps_hal` 崩溃循环 | 打开 OPlus 指纹驱动；一次性提示点掉后不再出现 |
| 容器启动后 Android 时间跳回 1970 | OpenWrt `sysfixtime` 用 `hwclock -s` 读宿主 RTC（停在 1970）并写入系统时钟；关机又 `hwclock -w` 写回 | `03` 禁用 `sysfixtime`/`sysntpd`/`hwclock --systz`；`04` 在 init 后把 `/dev/rtc0` 覆盖为 `/dev/null` |
| 容器每 30 秒失败重启并泄漏几百个实例 | pid 文件指向 unshare wrapper；失败时只杀 wrapper；veth peer 未创建 | 按 `/proc/<pid>/root` 杀整个进程树；等 PID namespace init；toybox 显式 `name` 创建 veth 并校验 peer；`04` 加锁 |
| `veth peer veth-owrt was not created` | 创建 veth 时 `ip` 解析到 BusyBox 或被并发 04 删除 | `04` 强制 toybox PATH；目录锁串行化；创建后校验 |
| Wi-Fi 是默认路由时 autorun 一直等 5G / 04 选不到 WAN | `ip route get 8.8.8.8` 返回 `wlan0`，旧逻辑只认默认路由 | `find_rmnet_wan` 用 `ip -4 route show table all` 找 rmnet 默认；autorun 等 180 秒；`04` 重试 30 秒 |
| 容器内 `date` 与宿主不一致 | 容器曾执行 `hwclock -s` / NTP | 容器禁用时间服务并隐藏 RTC；Android `auto_time=1`、`ntp_server=ntp.aliyun.com` |
| Magisk `service.d` 下 `veth-owrt` 反复创建失败且每 30 秒泄漏容器 | Magisk 在 BusyBox ash `ASH_STANDALONE=1` 模式运行脚本（忽略 `PATH`），BusyBox `ip` 建不出命名 peer、BusyBox `ps` 无 `-A -o` | `00_openwrt.sh`、`service_openwrt_autorun.sh`、`04` 三层 `unset ASH_STANDALONE` + `exec /system/bin/sh`，并改用 `pgrep -P` 严格匹配容器 init PID |
| PC 原生 IPv6 ping 外网 100% 丢包 | 宿主 `table 200` 原为 `<prefix>/64 dev veth-host`，Android 在 `veth-host` 上对 LAN 客户端发 NDP 解析失败 | 改为 `via fe80::2 dev veth-host onlink table 200`；PC ping `2400:3200::1` 34–53 ms、0% 丢包 |
| 容器冷启动后 `fw3` 规则为空（手机打不开 LuCI 或 LAN 无 NAT） | `04` 启动时与 `procd`/`S19firewall` 及异步 `netifd reload` 竞态 | 将 `/etc/init.d/firewall restart` 移至 `04` 末尾并校验重试；看门狗每 30 秒（5s 循环第 6 拍）在 LAN 与 WAN-only 双模式下执行 `ensure_container_fw()` 自愈 |
| 带电非 PD 扩展坞重插掉线 / 降级 USB 2.0 | 非 PD 5V 坞不会发 `PR_SWAP`，易触发 `oplus_otg_disable_work` 与 WARP D+/D- 探测 | 最终改用标准 USB-PD 3.0 拓展坞原生握手 USB 3.2 Gen 1（5000 Mbps），并干净回退 Run #6 `fix_oplus_warp_probe.patch` 与极性强制逻辑 |
| `r8152` 长时间满载 TX 几秒后 `Tx status -71` 永久假死 | ① `r8152` 忽略 `USB_QUIRK_NO_LPM` 强开芯片 U1/U2；② OnePlus 5.4 `xhci_align_td()` 用 32-bit `self.controller` 映射 SG bounce buffer 在 `swiotlb=0` + 8GB RAM 下报 `Cannot do DMA`；③ TX/RX/Intr `-EPROTO` 无自动复位（RX 静默 1,621 URBs/s 死循环） | 升级内置驱动至 **`r8152 v2.22.1-fix2`**（Run #9，0-KABI）：禁用 LPM、32-bit DMA 禁 SG（默认 `sg_en=disable`）、全端点单次防重入 `-EPROTO` 复位（150ms–2s 自愈）、收敛 `ocp_*` `WARN_ON_ONCE`；配合 5V 固定供电头实测 88 GB 零错零复位 |
| 无 SIM 卡时 OpenWrt 一直卡在等待 5G 不拉起 | 旧版 `autorun`/`04` 强制等待 `rmnet` 默认路由 | 无 SIM 时直接以 LAN-only 模式拉起容器与 LuCI（保留 `pref 90`），看门狗每 5 秒轮询并在插卡后自动接管 5G IPv4/原生 IPv6 `/64` |
| 重启后 Magisk 进入安全模式、模块全被禁用 | ColorOS 定时关机 + 电量耗尽连续在开机完成前触发多次 `shutdown,battery` 重启，踩中 Magisk 安全模式计数 | 关闭 ColorOS 定时关机，等待 `sys.boot_completed=1` 后再启动容器，并为 `autorun` / `04` 加单例锁与 PID cmdline 校验（独立降频/停充守护已于 2026-12-29 移除） |
| USB3 xHCI 中断漂移至小核 A55，熄屏下手动绑核失败 | Qualcomm `msm_irqbalance` 默认 `PRIO=1,1,1,1,0,0,0,0` 强制将中断拉回 A55，且 `IGNORED_IRQ=` 解析 **GICv3 hwirq**（非 Linux virq）；ColorOS 熄屏通过 `cpu4/core_ctl` 隔离 A78 核心 | `tune_net_perf()` 动态提取 `/proc/interrupts` 的 virq 与 GICv3 hwirq，带 `vendor_configs_file` SELinux 标签与 `/proc/mounts` 防叠加检查 bind-mount `msm_irqbalance.conf` 豁免 hwirq；先设 `cpu4/core_ctl` `max_cpus=min_cpus=3` 解除隔离再绑核 `cpu4`（`10`），并对 `veth-host`/`veth-owrt`/`eth0` 启用 RPS/RFS（`60`/`4096`） |
| 千兆全双工压测 TX 塌缩（482 Mbps）、满载延迟飙升至 `40–55 ms` | 容器继承 Android 5G WAN 的 `net.ipv4.tcp_rmem=524288 1048576 8808040`（8.8 MB，约千兆 LAN BDP 的 70 倍），导致 PC 端未限速发送队列堆积 bufferbloat 拖慢回程 ACK | `tune_net_perf()` 仅在容器 netns 内设置 `net.ipv4.tcp_rmem="4096 131072 524288"`（宿主 5G WAN 保持 8.8 MB 不变）；60s 全双工回升至 **1,765 Mbps 均速（峰值 1,804 Mbps）**、满载 ping **`5–8 ms`（均值 `6 ms`）**、单流 RX 维持 `938 Mbps` |

更完整的测试记录见 **[`TEST_REPORT.md`](TEST_REPORT.md)**。

---

## 9. 回滚

详见 **[`RECOVERY_AND_ROLLBACK.md`](RECOVERY_AND_ROLLBACK.md)**。工作区不再留存旧备份 `.img`（由用户在工作区外自行保管初始 Root boot 与 117 分区备份），最快回滚路径：

```powershell
$fb = ".tmp\platform-tools-34\platform-tools\fastboot.exe"
$backup = "<你的外部备份路径>"
& $fb flash boot_a "$backup\stock_magisk_boot.img"
& $fb reboot
```

这只回滚内核，不动数据分区。OpenWrt 容器故障通常不需要刷机，删掉 `/data/adb/service.d/00_openwrt.sh` 或 `touch /data/openwrt/disable_autorun` 即可。

---

## 10. Android OTA 与 KABI 复验

Android OTA 会覆盖 `boot`（自定义内核丢失）和 `vbmeta_a`（AVB 重新启用）。**是否需要重编内核，取决于新固件 vendor 模块的符号 CRC。**

流程：

1. 从新固件解包 `vendor_dlkm` / `vendor_boot` 里的 `.ko`；
2. 解析每个 `.ko` 的 `__versions`，生成新的 CRC 表；
3. 与当前 `artifacts/kernel_run9/Module.symvers` 对比；
4. 结果：
   - **1,607 个符号全部匹配** → 直接用现有 `Image` 重新打包 Magisk boot，刷 `boot_a`，**不用重编**；
   - **任意不匹配** → 必须按新固件源码重编内核，并重新跑 KABI 闸门。

当前黄金表 `configs/phone_kabi_crc.json` 对应 `LE2120_14.0.0.1901`。换固件后要重新生成。

---

## 11. 构建失败排查

GitHub Actions 运行页 → 失败步骤 → 展开日志：

- `Prepare KABI-safe config`：哪个 `CONFIG_*` 没开；
- `Compile kernel Image`：第一个 `error:`；
- `Verify 100% KABI CRC`：哪个符号 `MISSING` / `MISMATCH`；
- `Build out-of-tree r8152_2p5g.ko`：vermagic / CRC 问题；
- `Package AnyKernel3`：`Image` 是否生成。

KABI 失败时不要绕过闸门——刷进去会导致原厂模块拒绝加载，手机可能卡开机。
