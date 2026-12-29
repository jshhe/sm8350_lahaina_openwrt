# 一加 9 Pro (SM8350 / lemonadep) → OpenWrt 5G CPE

把一加 9 Pro 保留为一部正常的 Android 手机，同时让它承担 5G CPE / 软路由的职责：

- **Android 宿主**：基带、5G 数据、显示、相机、音频、内部 WiFi、指纹、充电全部留在原厂系统；
- **自定义 5.4 内核**：只做 KABI 安全的最小改动，补上 `PID_NS`、`DEVTMPFS`、`MACVLAN`、内置 `r8152 2.5G` 等容器/网络必需能力；
- **OpenWrt**：以 `unshare + chroot` 的 OS 级容器运行，负责 USB LAN、DHCP/DNS/RA、LuCI、SSH，并提供防火墙与代理的运行环境；
- **USB 网卡**：用 network namespace **直通**给 OpenWrt，成为容器的 `eth0`；
- **5G WAN**：不直通，留在 Android，通过 `veth` + 宿主 `iptables` NAT / 策略路由给容器使用；
- **IPv6**：运营商 `/64` 原生共享，**不做 NAT66**。

> **项目状态：已达生产稳定态（持续验证中）。**
> 最后一次上机验证：2026-12-29。Android 关键功能、CI Run #9 自定义内核（`52303125614`，**纯净 OnePlus 原厂树 + `r8152 v2.22.1-fix2`**，无 WARP 补丁）、容器（支持无 SIM 卡先启 LAN-only + 插卡后 5 秒自动接管 5G IPv4/原生 IPv6）、LuCI 中文、时间/RTC 隔离、标准 USB-PD 扩展坞 **USB 3.2 Gen 1（5000 Mbps）边充边用**、5 秒看门狗原地热挂、**5V 固定供电连续 11 分钟 / 88.00 GB 满载压测零错误零复位**，以及 **`tune_net_perf()` 60 秒连续全双工满载压测（863 Mbps RX + 902 Mbps TX = 1,765 Mbps 均速，峰值 1,804 Mbps / 93.7% GbE 全双工，`0.0000%` IRQ 漂移，满载 ping `5–8 ms` 均值 `6 ms`）** 均已通过；原厂全核全频与正常充电保持不变。
> 尚未完成：2.5G 网卡（RTL8156B/BG）冷启动复验、24–72 小时耐力测试。

---

## 1. 一句话架构

```text
Android 宿主 + namespace/chroot 容器 + USB 网卡 netns 直通 + 5G 宿主 NAT
```

不是虚拟机，不是 Docker，不是把整机刷成 OpenWrt 固件，也不是把 5G 基带直通给 OpenWrt。

```text
┌──────────────────── Android 宿主 (OOS 14 / LE2120_14.0.0.1901) ────────────────────┐
│  zygote / system_server / 显示 / 相机 / 音频 / 内部 WiFi / RIL / 指纹              │
│                                                                                    │
│  ┌──────────────── OpenWrt 容器 (mount/UTS/net/PID ns + chroot) ─────────────────┐  │
│  │ procd(PID 1) · netifd · dnsmasq · odhcpd · dropbear · uhttpd · LuCI(zh-cn)   │  │
│  │                                                                               │  │
│  │  eth0 192.168.2.1/24   ← USB 2.5G/1G 网卡（netns 直通）                       │  │
│  │  veth-owrt 10.200.1.2/30                                                      │  │
│  └───────────────────────────────────┬───────────────────────────────────────────┘  │
│                                      │ veth                                       │
│                         veth-host 10.200.1.1/30                                    │
│                         iptables MASQUERADE · ip rule 90/100/101                   │
│                         table 100 (IPv4) / table 200,201 (IPv6)                    │
│                                      │                                             │
│                              rmnet_dataX (5G)                                     │
└──────────────────────────────────────┼─────────────────────────────────────────────┘
                                       ▼
                                   运营商 5G
```

---

## 2. 当前状态

### 2.1 设备与系统基线

| 项目 | 值 |
| :--- | :--- |
| 机型 | OnePlus 9 Pro / `lemonadep` / LE2120（国行） |
| Android | OOS 14 `LE2120_14.0.0.1901` |
| Bootloader | 已解锁 |
| AVB / dm-verity | A 槽已关闭，`vbmeta_a` flags = `0x3` |
| Root | Magisk 31.1 (`31.1:MAGISK:R`) |
| 内核 | Linux `5.4.254-qgki-gd2a1055adeb0`（`#1 SMP PREEMPT Mon Dec 28 13:22:48 UTC 2026`，GitHub Actions run9，build `52303125614`，内置 `r8152 v2.22.1-fix2`，纯净原厂树无 WARP 补丁） |
| KABI | **1,607 / 1,607** 导出符号 CRC 与原厂 99 个 `.ko` 完全匹配（开机实载 61 个原厂模块） |
| `Image` | 48,417,280 字节，SHA256 `abd8bab4753fc8bb82964b23aad54c82bf127fc3f6581e73ab7f8ce37ab5c9ca` |
| 当前 boot | `artifacts/kernel_run9/new-boot-custom-v7-magisk31.1.img`（201,326,592 字节，SHA256 `4fe194accf6400497ab8041543888f3771bca5a62de3aed0f5f57f6f4c650efa`） |
| 原厂 / 初始回滚备份 | 由用户保存在工作区外（原厂 Root boot 与 117 分区全量备份，工作区内不再留存旧备份 `.img`） |
| OpenWrt | 21.02.7 `armvirt/64`，`fw3` + `iptables-legacy` |
| 容器形式 | `unshare -m -u -n -p -f` + `chroot`，`procd` 是容器内 PID 1 |
| LAN | `eth0` = `192.168.2.1/24`（USB 2.5G/1G 网卡） |
| WAN | `veth-owrt` = `10.200.1.2/30` → 宿主 `veth-host` = `10.200.1.1/30` → 5G |

### 2.2 已验证能力

| 能力 | 结果 | 说明 |
| :--- | :---: | :--- |
| Android 正常开机 / 图形界面 | ✅ | 1440×3216 120Hz，触控正常 |
| 5G 数据 | ✅ | `rmnet_dataX` 获取 IPv4，容器内 ping `223.5.5.5` 0% 丢包 |
| 5G CA（CMCC n41+n79） | ✅ | EFS 修复后 1100+ Mbps；详见 2.3 |
| 原厂模块兼容 | ✅ | 99 个 `.ko` 的 1,607 个符号需求全部满足；开机实载 61 个原厂模块，`msm_drm` / `wlan` / `camera` / 音频正常 |
| 指纹 | ✅ | `fps_hal=running`、`/dev/goodix_fp`、TEE `goodixfp` 正常 |
| 音频 / 相机 / 内部 WiFi | ✅ | 均保持 Android 原生功能 |
| USB 2.5G/1G 网卡与满载长稳 | ✅ | 内置 `r8152 v2.22.1-fix2`（遵守 `USB_QUIRK_NO_LPM`、`sg_en=disable` 防 32-bit DMA 越界、TX/RX/Intr 统一 `-EPROTO` 150ms–2s 自愈）；5V 供电下 11 分钟 / **88.00 GB** 满载压测零错误、零复位 |
| `PID_NS` | ✅ | `unshare -p -f` 内 PID=1，`procd` 不会误杀 Android |
| OpenWrt 服务 | ✅ | `procd` / `ubusd` / `uhttpd` / `dropbear` / `dnsmasq` / `odhcpd` / `fw3` |
| LAN DHCP | ✅ | PC 自动获得 `192.168.2.227/24` |
| LuCI | ✅ | 中文界面，PC `http://192.168.2.1/` 与手机浏览器 `http://10.200.1.2/` 均可访问 |
| 容器防火墙 (`fw3`) | ✅ | `04` 末尾重启 + 看门狗每 30 秒双模式自愈（LAN 与 WAN-only 均覆盖），`zone_wan_input`（`Allow-Host-UI`）与 `MASQUERADE` 生效 |
| IPv4 NAT | ✅ | LAN → veth → 宿主 MASQUERADE → 5G，PC ping `223.5.5.5` 0% 丢包 |
| 原生 IPv6 | ✅ | PC 自动获得运营商 `/64`，宿主 `table 200` 经 `via fe80::2 onlink` 转发，ping `2400:3200::1` 0% 丢包 |
| 双向千兆网络与 USB3 IRQ 调优 | ✅ | 幂等 `tune_net_perf()`（GICv3 hwirq 精准豁免 `msm_irqbalance` + A78 `core_ctl` 防隔离 + IRQ→`cpu4` + RPS/RFS `cpu5,6` + 容器 `tcp_rmem`）；60s 全双工实测 **1,765 Mbps 均速（峰值 1,804 Mbps）**、**0.0000% IRQ 漂移**、满载 ping `5–8 ms`（均值 `6 ms`）、单流 RX `938 Mbps` |
| 原生性能与开机防安全模式 | ✅ | 保留原厂全核在线（`0-7` 全频）与正常充电策略（已按用户需求移除独立降频/停充守护脚本）；自启脚本等待 `sys.boot_completed=1` 后再拉起容器，防止开机早期触发 Magisk 安全模式 |
| 宿主时间 | ✅ | 容器不再读写 RTC；重启后由 Android NTP 校正 |
| 标准 PD 扩展坞 USB 3.0 & 原地热挂 | ✅ | 标准 USB-PD 3.0 拓展坞原生握手 `USB 3.2 Gen 1`（5000 Mbps）边充边用（已回退非 PD 坞 WARP 补丁与极性强制逻辑）；5 秒看门狗 + `attach_lan_inplace()` 原地热挂，无 SIM 时先启 LAN-only、插卡后自动接管 5G IPv4/IPv6 |
| 开机自启 | ✅ | 免手操冷启动通过（单 `procd`、0 泄漏；无卡先启 LAN/LuCI，有卡 5 秒自动挂载 5G）；2.5G 网卡冷启动待复验 |

详细的测试过程、缺陷与修复记录见 **[`TEST_REPORT.md`](TEST_REPORT.md)**。

### 2.3 5G 载波聚合（CMCC n41+n79）

> 这部分是 **Android modem 配置修复**，与 OpenWrt 容器、内核无关，属于独立的 `Cellular/` 子项目。

**现象**：OnePlus 9 Pro 在 CMCC SA 下默认只跑单载波。同一位置、同一时段：

| 设备 / 配置 | 实测 |
| :--- | ---: |
| 小米 17 Pro Max，CA 关 | ~800 Mbps |
| 小米 17 Pro Max，CA 开 | ~1200 Mbps |
| 一加 9 Pro，修改前 | 800–900 Mbps |
| 一加 9 Pro，修改后 | **1100+ Mbps** |

**排除项**：n79 主载波实测 RSRP 约 -67 dBm / SINR 30；电池约 30.9°C；单卡；ColorOS Smart 5G 已关闭；同位置小米 CA 关 800 / 开 1200。因此不是信号弱、温控、双卡抢射频或网络负载。

**根因**：一加 CMCC 运营商 MBN 把 TDD+TDD NR 载波聚合关掉了。对应 NV 项：

```text
/nv/item_files/modem/nr5g/RRC/cap_control_nrca_t_plus_t_band_combos
```

| 来源 | MBN 值 | 对应运行时值 |
| :--- | :--- | :--- |
| 一加通用 MBN | `07 01 01 01` | `01 01 01` |
| 一加 CMCC `OPLUS_CMCC_OpenMkt` | `07 00 00 00` | **`00 00 00`** |
| 小米 11 Pro CMCC `Volte_OpenMkt` | `07 01 01 01` | `01 01 01` |

MBN 记录格式是 `02 00 <len> 00 <1 字节版本> <值>`，所以 4 字节 `07 00 00 00` 对应运行时 EFS 的 3 字节 `00 00 00`。一加 CMCC 的两条运行时 EFS（含 `_Subscription01`）已实测为 `00 00 00`；其余行是按 MBN 格式推导。n41 和 n79 都是 TDD，这一项就是 SA 下 T+T 聚合的开关。

**修复方式**：不直接改 MBN 文件（modem 只在 MBN 版本变化时重新应用，改内容不触发），而是通过 USB diag + QCSuper 的 EFS shell 直接写运行时 NV：

1. 手机切 `sys.usb.config=diag,adb`，Windows 用 Zadig 给 `22d9:276c` 的 Interface 0 装 WinUSB；
2. **抓包/写 EFS 前必须停掉 adb server**，否则 libusb 打开复合设备会被 ADB 接口拒绝；
3. 用 QCSuper `--efs-shell` 把 3 字节 `01 01 01` 写入两条路径：

```text
/nv/item_files/modem/nr5g/RRC/cap_control_nrca_t_plus_t_band_combos
/nv/item_files/modem/nr5g/RRC/cap_control_nrca_t_plus_t_band_combos_Subscription01
```

4. 重启手机，让 modem 重新读取 EFS。

EFS 写入重启后保持（已验证多次重启）。

**注意事项**：

- 直接改 `/data/vendor/modem_config/.../mcfg_sw.mbn` **无效**，因为 MBN 版本号没变，modem 会跳过；
- 一加的 `mPhysicalChannelConfigs` 结构残缺（`mBand=0`、`mChannelNumber=invalid`、`mBandwidth=0`），QMI `Get RF Band Information` 也只报一组 band，**都不能可靠判断载波数**；
- 最硬的证据是抓 RRC 看 `sCellToAddModList`；当前结论主要基于速度对比、EFS 值和持久性，RRC 抓包仍列为可选项；
- 系统 OTA 可能重新应用 MBN 并覆盖 EFS，升级后若速度回落，用同样方法重新写入 `01 01 01`；
- **还原**：把两条路径写回 `00 00 00`，重启。原厂 MBN 备份在 `/sdcard/Download/mcfg_sw.mbn.orig`，md5 `c6d360938f865863eb32daa3574a3630`；
- 该操作只改 modem EFS，不碰 boot/kernel/分区，和 OpenWrt 的 `/data/openwrt/` 完全独立。

完整命令、QCSuper 环境、采集/解析脚本和 QMI 测试工具见 **[`Cellular/README.md`](Cellular/README.md)**。

---

## 3. 关键设计决策

### 3.1 为什么是容器，不是 VM / 整机 OpenWrt

- 5G 基带依赖 Android 的 RIL/QMI、厂商 modem 固件和 Android telephony 栈，OpenWrt 没有这套东西；
- 保留 Android 才能继续使用相机、显示、音频、内部 WiFi、指纹和快充；
- 容器共享宿主内核，没有 VM 的 CPU/内存开销，也不需要给 OpenWrt 单独编内核；
- `procd` 需要独立 PID namespace 才能安全地当 PID 1，否则它会按宿主 PID 误杀 `zygote` / `system_server`。

### 3.2 为什么必须自定义内核

原厂内核缺几样关键能力：

| 能力 | 原厂 | 自定义 | 用途 |
| :--- | :---: | :---: | :--- |
| `CONFIG_PID_NS` | ❌ | ✅ | 容器内 `procd` 安全当 PID 1 |
| `CONFIG_DEVTMPFS` | ❌ | ✅ | 容器 `/dev` 正常 |
| `CONFIG_MACVLAN` | ❌ | ✅ | 备用网络方案 |
| 内置 `r8152 v2.22.1-fix2` | 旧驱动 | ✅ | RTL8156/B 2.5G 与 RTL8153 1G，修复 SM8350 LPM / 32-bit xHCI SG DMA / TX+RX+Intr `-EPROTO` 自愈 |
| OPlus 指纹驱动 | 原厂名 | ✅ | 修复 `fps_hal` 崩溃与开机弹窗 |

为了不破坏原厂 99 个 `.ko` 的 ABI，自定义内核坚持 **最小 KABI 变更**：

- 开启：`PID_NS`、`DEVTMPFS`、`MACVLAN`、`IP6_NF_NAT`、`VETH`、`BRIDGE`、`TUN`、`OVERLAY_FS`、`TPROXY`、`SOCKET`、`r8152` 等；
- 保持关闭：`NF_TABLES`、`BRIDGE_NETFILTER`、`VLAN_8021Q`、`SYSVIPC`、`USER_NS` 等会改变结构体布局/CRC 的选项；
- 显式 `CONFIG_RELR=n`，保持原厂 RELA 重定位格式；
- 构建流程在打包前执行 **1,607 个符号 CRC 硬闸门**，不匹配直接失败，不会产出可刷入的 boot。

### 3.3 为什么是 OpenWrt 21.02

内核 `CONFIG_NF_TABLES=n`，而 22.03+ 默认 `fw4` + nftables。21.02 是最后一个默认 `fw3` + `iptables-legacy` 的版本，和当前内核能力完全对齐。

不是“5.4 内核跑不了新 OpenWrt”。23.05 的 arm64 用户态可以在 5.4 上运行，但必须禁用 `fw4`，且脚本要适配 `option device` 等差异。24.10 还改用 `apk`，迁移成本更高。

### 3.4 为什么 5G 和内部 WiFi 都不直通

- **5G**：`rmnet_dataX` 背后是 Android RIL/QMI + 厂商 modem 固件，OpenWrt 没有拨号栈；直通 netdev 也拨不了号。正确做法是 Android 做 WAN，容器通过 veth + NAT 使用它。
- **内部 WiFi**：`qcacld-3.0` / `cnss2` 是厂商驱动，AP 模式依赖厂商 `hostapd`、BDF 校准数据（`/mnt/vendor/persist`）和 `cnss-daemon`。把 `wlan0/wlan2` 移进容器会直接打断 Android WiFi/热点，且容器里没有 BDF 和厂商 hostapd，AP 起不来。

如果要让 OpenWrt 自己发 WiFi，现实路径是 **USB WiFi 网卡**（MT76 / RTW88 等 upstream 驱动），把驱动编进内核，再把 netdev 移进容器。内部 WiFi 不在考虑范围内。

### 3.5 USB 网卡 netns 直通

```bash
/data/adb/magisk/busybox ip link set eth0 netns <container-pid>
```

- 只有 USB 网卡被直通，容器拿到真实 LAN 口；
- 容器内统一改名为 `eth0`，配置 `192.168.2.1/24`；
- 宿主不再参与 LAN 侧 DHCP/NAT，避免双层 NAT；
- 网卡热插拔与标准 USB-PD 扩展坞切换由 **5 秒快速看门狗** + `attach_lan_inplace()` 原地热挂（不重启 `procd`、不断 `10.200.1.2`，重配 IPv4/原生 IPv6 `/64`/`table 200`，仅在失败时回退 `04`）兜底；无 SIM 卡时也会先拉起 LAN-only + LuCI，插卡/5G 就绪后 5 秒内自动接管 IPv4/IPv6 WAN。
- **24/7 供电建议（经 A/B 压测实证）**：配合标准 USB-PD 拓展坞，**优先使用 5V 固定供电充电头**（而非 9V PD 升压或无线充）。实测 5V 供电下连续 11 分钟 / **88.00 GB**（含 915 Mbps TX 与 1.2 Gbps 均衡双向）**零错误、零丢包、零 USB 复位**且机身低温（满载 60 秒 1.76 Gbps 全双工压测下电池温度 `30.0°C`）；使用 9V PD 时因拓展坞内部 DC-DC 纹波偶发每 ~15 GB 1 次 `-71`，由 `v2.22.1-fix2` 在 150 ms–2 秒内自动无感自愈。

### 3.6 IPv6

采用和 Android 热点相同的模型：**运营商 `/64` 同时用于上游和 LAN，按地址转发，不做 NAT66**。详见 **[`IPV6_NOTES.md`](IPV6_NOTES.md)**。

### 3.7 双向千兆网络与 USB3 IRQ 调优（`tune_net_perf`）

`scripts/04_start_openwrt_and_network.sh` 与 `service_openwrt_autorun.sh` 内置幂等 `tune_net_perf()`（在容器启动、`attach_lan_inplace()` 热挂以及 30 秒周期看门狗中自动维护），一次性根治千兆全双工不均衡、熄屏断绑核与 LAN bufferbloat：

1. **精准豁免 `msm_irqbalance`（GICv3 hwirq）**：Qualcomm `msm_irqbalance` 默认 `PRIO=1,1,1,1,0,0,0,0` 会把 USB3 xHCI 中断拉回小核 A55，且 `IGNORED_IRQ=` 解析的是 **GICv3 hwirq**（而非 Linux virq）。`tune_net_perf()` 动态解析 `/proc/interrupts`（`xhci-hcd:usb|dwc3`）的 `virq` 与 `hwirq`（不硬编码中断号），将 `hwirq` 追加生成 `/data/openwrt/run/msm_irqbalance.conf` 并赋予 SELinux 上下文 `u:object_r:vendor_configs_file:s0`，经 `/proc/mounts` 检查防止叠加挂载后 bind-mount 到 `/vendor/etc/msm_irqbalance.conf`，仅在变更时重启 `vendor.msm_irqbalance`。
2. **A78 `core_ctl` 防隔离 + IRQ 绑核 + RPS/RFS**：针对 ColorOS 熄屏时 `cpu4/core_ctl` 隔离 A78 核心导致绑核失效的问题，先将 `cpu4/core_ctl/{max_cpus,min_cpus}` 设为 `3` 保持 `cpu4,5,6` 在线，再将 USB3 xHCI IRQ 绑核至 A78 `cpu4`（`smp_affinity=10`）；在 `veth-host`、容器 `veth-owrt` 与容器 `eth0` 上启用 RPS/RFS（`rps_cpus=60` 指向 A78 `cpu5,6`，`rps_flow_cnt=4096`，`rps_sock_flow_entries=32768`，`flow_limit_cpu_bitmap=60`，`netdev_budget=600`，`netdev_max_backlog=2000`），并保持 `ethtool -C eth0 rx-usecs=15` 与 BQL `limit_min=0` 不变。
3. **容器隔离 `tcp_rmem` 消除 LAN Bufferbloat**：仅在容器 netns 设置 `net.ipv4.tcp_rmem="4096 131072 524288"`（Android 宿主 5G WAN 维持 `524288 1048576 8808040` 不变），消除 8.8 MB 接收窗口在千兆 LAN 侧引发的 `40–55 ms` 发送队列积压，同时保留 `938 Mbps` 单流 RX 线速。

60 秒连续全双工实测（双进程 `5201 RX + 5202 TX`，各 `-P 4`）：**863 Mbps RX + 902 Mbps TX = 1,765 Mbps 均速（峰值 1,804 Mbps，达千兆 TCP 全双工理论极限 93.7%）**，满载 ping **`5–8 ms`（均值 `6 ms`）**，`vendor.msm_irqbalance` 运行期间 **`0.0000%` IRQ 漂移**（`+639,284` 全部命中 `cpu4`），`0` 复位/`0` 新 AVC。

---

## 4. 目录结构

### 4.1 仓库

```text
sm8350_lahaina/
├── .github/workflows/          # 云端内核构建 + KABI 校验（build_kernel.yml）
├── configs/                    # 原厂 config、1,607 符号 CRC 黄金表
├── drivers/r8152/              # Realtek v2.22.1-fix2 驱动源码（0-KABI：LPM / SG DMA / -EPROTO 自愈）
├── firmware/rtl_nic/           # RTL8156 固件
├── anykernel/                  # AnyKernel3 配置
├── magisk/                     # r8152 兜底 Magisk 模块模板
├── scripts/                    # 01/01b/02/03/04/05/06、KABI 校验
├── service_openwrt_autorun.sh  # 开机自启（无卡 LAN-only + 5G 自动接管）+ 5 秒看门狗 + 原地热挂 + 网络调优
├── Cellular/                   # 5G n41+n79 CA 修复、QMI/抓包工具与记录
├── artifacts/kernel_run9/      # 当前 Run #9 构建产物与活跃 boot（本地，不提交）
├── openwrt_rootfs/             # OpenWrt rootfs tar.gz（本地，不提交）
└── *.md                        # 文档
```

> 手机初始原厂 Root boot、117 分区全量备份与官方固件解包由用户在**工作区外**独立保管，本仓库工作区不再留存旧备份 `.img`（详见 [`RECOVERY_AND_ROLLBACK.md`](RECOVERY_AND_ROLLBACK.md)）。

### 4.2 手机运行目录（硬性规则）

OpenWrt 相关的包、软件、配置、脚本、镜像、状态、日志**只允许**放在 `/data/openwrt/`：

```text
/data/openwrt/
├── rootfs/      # OpenWrt 系统：软件包、二进制、/etc/config 配置
├── scripts/     # 03/04/05、自启脚本
├── packages/    # .ipk 包（如 luci-base）
├── images/      # rootfs tar.gz
├── run/         # container.pid / autorun.pid / msm_irqbalance.conf
└── logs/        # autorun / network / init 日志
```

Magisk 只保留一个入口：

```text
/data/adb/service.d/00_openwrt.sh   # 清除 Magisk ASH_STANDALONE 并 exec /system/bin/sh /data/openwrt/scripts/service_openwrt_autorun.sh
```

不得再创建 `/data/adb/openwrt/`，也不要把 OpenWrt 脚本/包放到 `/sdcard`、`/data/local/tmp`。

---

## 5. 文档索引

| 文档 | 内容 |
| :--- | :--- |
| [`README_BUILD.md`](README_BUILD.md) | 内核构建、KABI 配置、刷机、OpenWrt 部署、验证与排错 |
| [`TEST_REPORT.md`](TEST_REPORT.md) | 已完成的测试、实验、缺陷与修复记录 |
| [`IPV6_NOTES.md`](IPV6_NOTES.md) | 原生 `/64` 共享、策略路由、NAT66 取舍与实测 |
| [`TIME_NOTES.md`](TIME_NOTES.md) | 容器时钟/RTC 事故根因、修复与验证 |
| [`Cellular/README.md`](Cellular/README.md) | 5G n41+n79 载波聚合修复、QCSuper EFS 写入、还原与工具 |
| [`MASTER_PLAN.md`](MASTER_PLAN.md) | 总计划、阶段执行记录、决策与剩余工作 |
| [`RECOVERY_AND_ROLLBACK.md`](RECOVERY_AND_ROLLBACK.md) | 备份清单、Fastboot / 9008 回滚、软故障恢复 |
| [`AVB_DISABLED.md`](AVB_DISABLED.md) | AVB / dm-verity 关闭记录与注意事项 |

---

## 6. 快速开始

### 6.1 构建内核

GitHub Actions → **Build OnePlus 9 Pro 5.4 Kernel (OpenWrt + RTL8156B)** → Run workflow。

构建完成后必须看到：

```text
SUCCESS: 100% KABI CRC match with all 99 stock phone modules!
```

### 6.2 刷入

推荐用 **Kernel Flasher** 刷 `AnyKernel3-OnePlus9Pro-OpenWrt-5.4.zip`（保留 Magisk ramdisk）；也可以直接 fastboot 刷已打包好的 `artifacts/kernel_run9/new-boot-custom-v7-magisk31.1.img`。详见 [`README_BUILD.md`](README_BUILD.md) 第四节。

### 6.3 部署 OpenWrt

```bash
adb shell su -c "sh /data/openwrt/scripts/03_setup_openwrt_rootfs.sh"
adb shell su -c "sh /data/openwrt/scripts/04_start_openwrt_and_network.sh"
```

### 6.4 访问

| 来源 | 地址 |
| :--- | :--- |
| 电脑接 USB 网卡（LAN） | `http://192.168.2.1/` |
| 手机浏览器（宿主走 veth WAN） | `http://10.200.1.2/` |
| SSH（LAN） | `ssh root@192.168.2.1` |

> 容器有独立 network namespace，手机浏览器的 `localhost` 访问不到容器；必须用 `10.200.1.2`。

### 6.5 生产环境 USB 3.0（5000 Mbps）验证指南

接入带电扩展坞 + USB 网卡后，判断是否真正跑在 **USB 3.0 SuperSpeed（5 Gbps）** 的**唯一权威依据**：

- `/sys/bus/usb/devices/3-[1-9]*/speed` = **`5000`**（Mbps，挂在 `usb3` 总线）且 `version` = `3.00` / `3.20`；若降级到 USB 2.0，设备会出现在 `2-1`，`speed` = **`480`**；
- 同时核对 `ethtool -i eth0`（容器内）显示 **`v2.22.1-fix2`**、`rtl_adv/sg_en` = **`disable`**，以及 `power_role` 包含 `[sink]`（标准 USB-PD 扩展坞）。

> **注意（防误判）**：
> - `a600000.ssusb/speed` 返回 `super-speed` 只代表控制器**最大硬件能力**，不代表当前已协商 USB 3.0；
> - `eth0` 的 RJ45 链路速率（`1000` / `2500` Mbps）只反映网线侧协商速度，**二者都不能证明 USB 侧跑在 USB 3.0**。

一行核验命令：

```bash
adb shell su -c 'for d in /sys/bus/usb/devices/[23]-[1-9]*; do [ -f "$d/idVendor" ] && echo "$(basename $d) $(cat $d/idVendor):$(cat $d/idProduct) bcd=$(cat $d/bcdDevice) speed=$(cat $d/speed)Mbps usb=$(cat $d/version | tr -d " ") quirks=$(cat $d/quirks) $(cat $d/product 2>/dev/null)"; done; echo "mode=$(cat /sys/devices/platform/soc/a600000.ssusb/mode) power=$(cat /sys/class/typec/port0/power_role) data=$(cat /sys/class/typec/port0/data_role) usb_volt=$(cat /sys/class/power_supply/usb/voltage_now 2>/dev/null)"'
```

---

## 7. 已知限制

1. **21.02 已 EOL**：feed 冻结；换 23.05 需要禁用 `fw4`，换 24.10 还要处理 `apk`。
2. **容器防火墙与宿主边界**：容器内 `fw3`（`iptables-legacy`）已由 `04` 末尾重启并由看门狗每 30 秒（5 秒循环第 6 拍）在 LAN 与 WAN-only 双模式下调用 `ensure_container_fw()` 自动自愈（`Allow-Host-UI` 与 `MASQUERADE` 均生效），但无 user namespace/cgroup 隔离，外层 WAN 与原生 IPv6 转发边界仍在 Android 宿主侧。
3. **没有 user namespace / cgroup 隔离**：容器 root 就是宿主 root。
4. **Android 必须先启动**：容器由 Magisk `service.d` 在 Android 起来后拉起，不是独立双系统。
5. **5G 对 OpenWrt 不可见**：没有 QMI/MBIM，WAN 依赖 Android 数据连接。
6. **内部 WiFi 不能直通**：热点仍是 Android 的 AP，其客户端在 `192.168.69.0/24`，与容器 LAN 隔离。
7. **IPv6 前缀与 5G 切换自动刷新**：看门狗已支持无 SIM 卡先启 LAN-only、插卡/重拨后 5 秒内由 `ensure_wan()` + `ensure_wan_v6()` 自动挂载/刷新 5G IPv4 与原生 IPv6 `/64`（兼容 CLAT `v4-rmnet*`）；目前仅处理 `/64` 前缀。
8. **Android OTA 会覆盖 `boot` / `vbmeta`**：升级后要重新验证 KABI 并重新刷内核（ColorOS 14 建议通过 Magisk hosts + 禁用 `com.oplus.ota`/`upgradeguide`/`sau` 可逆拦截系统更新弹窗，防止误点丢 Root）。
9. **2.5G 网卡冷启动与长稳测试待验收**：千兆 USB 网卡（RTL8153B `0bda:8153` `bcdDevice=310d`，USB 3.2 Gen 1 5000 Mbps）在标准 PD 拓展坞 + 5V 固定供电 + `r8152 v2.22.1-fix2` 下已完成 11 分钟 / 88.00 GB 零错零复位压测与免手操冷启动；2.5G 网卡（RTL8156B/BG）冷启动及 24–72 小时耐力测试仍待验收。请务必使用标准 USB-PD 扩展坞 + 干净的 5V 充电头（勿用非 PD 5V 坞，并关闭系统定时关机以防电量耗尽触发 Magisk 安全模式）。
10. **AG / Clash 未预装**：容器具备 `TPROXY` / `TUN` / iptables 能力，但需要自行部署，且只能用 iptables，不能用 nftables。
11. **手机 RTC 不可写**：`hwclock -w` 返回 `RTC_SET_TIME: Permission denied`（Permissive 下也一样），RTC 仍停在 1970；Android 依靠 NTP 校正，容器已完全禁止读写 RTC。详见 [`TIME_NOTES.md`](TIME_NOTES.md)。
12. **5G CA 依赖 modem EFS**：`n41+n79` 修复写在运行时 NV，不随 OpenWrt 容器；系统 OTA / 恢复出厂可能覆盖，需要复查并按 [`Cellular/README.md`](Cellular/README.md) 重新写入。

---

## 8. 附录：官方内核源码调研

一加官方在 [OnePlusOSS](https://github.com/OnePlusOSS) 下开源 SM8350 代码。一加 9 Pro 全生命周期基于 Linux 5.4（高通 GKI v1），Android 14 对应分支：

| 系统版本 | 分支 | 内核 |
| :--- | :--- | :--- |
| Android 14 (OOS/ColorOS 14) | `oneplus/sm8350_u_14.0.0_oneplus9` | 5.4.254 |
| Android 13.1 | `oneplus/sm8350_t_13.1.0_oneplus9` | 5.4.210 |
| Android 13.0 | `oneplus/sm8350_t_13.0.0_op9` | 5.4.147 |
| Android 12.1 | `oneplus/sm8350_s_12.1_op9` | 5.4.147 |
| Android 12.0 | `oneplus/SM8350_S_12.0_9Pro` | 5.4.86 |
| Android 11 | `oneplus/SM8350_R_11.0` | 5.4.61 |

主内核仓库：`android_kernel_oneplus_sm8350`；厂商驱动/设备树：`android_kernel_modules_and_devicetree_oneplus_sm8350`。SM8350 不在新版 `kernel_manifest` 中，仍使用 `build/build.sh` 体系。`kernel_manifest` 只覆盖 SM8450 及更新平台。

---

## 9. 许可

本项目代码以 **GPL-2.0** 发布，详见 [`LICENSE`](LICENSE) 与 [`NOTICE`](NOTICE)。Realtek 固件遵循其原始许可证。
