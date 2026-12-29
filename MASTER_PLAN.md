# 总计划与执行记录（As-Built）

> 项目：一加 9 Pro（SM8350 / lemonadep / LE2120）→ Android + OpenWrt 5G CPE
> 状态：**主链路、Run #9 `r8152 v2.22.1-fix2` 内核、标准 USB-PD 扩展坞 + 5V 固定供电（88.00 GB 满载压测零错零复位）、`tune_net_perf()` 60 秒全双工压测（1,765 Mbps 均速 / 峰值 1,804 Mbps，`0.0000%` IRQ 漂移，满载 ping `5–8 ms`）、无 SIM 卡 LAN-only 启动 + 插卡自动 5G 接管、原地热挂与安全模式加固均已验收通过**；剩余 2.5G 网卡冷启动复验、24–72 小时耐力测试及可选项。
> 最后更新：2026-12-29

---

## 0. 目标与非目标

### 目标

1. 保留 Android 原生图形界面、相机、音频、内部 WiFi、指纹、5G 基带；
2. 让手机同时成为一台 5G CPE：USB 网卡做 LAN，5G 做 WAN；
3. OpenWrt 提供 DHCP / DNS / RA / LuCI / SSH / 防火墙 / 代理能力；
4. 2.5G 驱动内置内核，不依赖 Magisk 模块；
5. 保留 Android 原厂全核全频（`0-7`）与正常充电策略，同时通过 USB3 中断绑核、RPS/RFS 与容器侧 `tcp_rmem` 调优实现千兆双向满速；
6. 所有 OpenWrt 文件集中在 `/data/openwrt/`；
7. 内核可云端构建，KABI 可验证，失败可回滚。

### 非目标

- 不把整机刷成 OpenWrt；
- 不把 5G 基带直通给 OpenWrt；
- 不把内部 WiFi 直通给 OpenWrt；
- 不使用 WSL2 编译；
- 不长期保留多个 Magisk 模块入口。

---

## 1. 最终架构

```text
[Bootloader 解锁] → [AVB 关闭] → [Magisk 31.1] → [自定义 5.4.254 run9 boot]
                                                          │
                                                   Android 正常启动
                                                          │
                                          Magisk service.d/00_openwrt.sh
                                                          │
                                      unshare -m -u -n -p -f + chroot
                                                          │
                                            OpenWrt 21.02.7 (/data/openwrt/rootfs)
                                                          │
                     ┌────────────────────────────────────┴────────────────────────────────────┐
                     │                                                                         │
          USB 2.5G/1G 网卡 (netns 直通)                                         veth-owrt 10.200.1.2/30
             容器 eth0 192.168.2.1/24                                              veth-host 10.200.1.1/30
                     │                                                                         │
               PC / 交换机                                                      Android iptables MASQUERADE
                                                                                           │
                                                                                     rmnet_dataX (5G)
```

---

## 2. 阶段执行记录

| 阶段 | 内容 | 状态 | 证据 |
| :---: | :--- | :---: | :--- |
| 1 | 验机、确认型号/固件/分区 | ✅ | `LE2120_14.0.0.1901` |
| 2 | Bootloader 解锁 | ✅ | `ro.boot.verifiedbootstate=orange` |
| 3 | Magisk Root | ✅ | 初始 30.7，现已升级 `31.1:MAGISK:R` |
| 4 | 关闭 AVB / dm-verity | ✅ | `vbmeta_a` flags `0x3`，见 `AVB_DISABLED.md` |
| 5 | 117 分区全量备份 | ✅ | 14.29 GiB + SHA256（用户工作区外保管） |
| 6 | 合并恢复集 | ✅ | 60 官方 + 57 phone-only（用户工作区外保管） |
| 7 | 内核源码/工具链/工作流 | ✅ | `.github/workflows/build_kernel.yml` |
| 8 | 自定义内核编译 | ✅ | CI run9 build `52303125614`（纯净原厂树 + `r8152 v2.22.1-fix2`） |
| 9 | KABI 1,607 符号校验 | ✅ | 1,607/1,607 匹配；开机实载 61 个原厂模块 |
| 10 | 刷入自定义 boot | ✅ | `artifacts/kernel_run9/new-boot-custom-v7-magisk31.1.img`（SHA256 `4fe194ac…4c650efa`） |
| 11 | Android 功能回归 | ✅ | 显示/音频/相机/WiFi/指纹/5G |
| 12 | 指纹修复 / 弹窗定位 | ✅ | `fps_hal=running`，一次性提示 |
| 13 | 2.5G/1G 内置驱动 | ✅ | `r8152 v2.22.1-fix2`（LPM/SG DMA/`-EPROTO` 自愈），模块已移除 |
| 14 | PID namespace 验证 | ✅ | 容器内 PID=1 |
| 15 | OpenWrt rootfs 部署 | ✅ | 21.02.7 armvirt/64 |
| 16 | 容器服务 | ✅ | procd/ubusd/uhttpd/dropbear/dnsmasq/odhcpd |
| 17 | USB 网卡 netns 直通 | ✅ | 容器 `eth0 192.168.2.1/24` |
| 18 | IPv4 NAT / 策略路由 | ✅ | PC DHCP、5G 出口 |
| 19 | 原生 IPv6 `/64` | ✅ | PC 可 ping 容器与外网 |
| 20 | LuCI 中文 | ✅ | `lang="zh-cn"`，标题“概览” |
| 21 | 历史电源/充电守护（已移除） | ➖ | 早期曾验证独立限频/停充守护；2026-12-29 按用户需求移除，恢复原厂全核在线（`0-7`）与正常充电 |
| 22 | 开机自启 / 看门狗 | ✅ | 5s 快速看门狗 + 30s 周期检查（含 `tune_net_perf()`）；千兆 RTL8153 冷启动与原地热挂通过；2.5G 待复验 |
| 23 | 目录统一 `/data/openwrt` | ✅ | 唯一入口 `service.d/00_openwrt.sh`（清 `ASH_STANDALONE`） |
| 24 | 仓库审计 / 历史压缩 / 清理 | ✅ | 无密钥/序列号，移除废旧预 CI 脚本与工作区临时旧备份 `.img`，GPL-2.0 + NOTICE |
| 25 | 容器时钟/RTC 隔离 | ✅ | 禁用 sysfixtime/sysntpd，RTC 覆盖为 null |
| 26 | 容器泄漏清理 / 04 加锁 | ✅ | 2002 进程/196 netns → 1 容器 |
| 27 | Magisk `ASH_STANDALONE` 与 `fw3` 竞态修复 | ✅ | 三层清 `ASH_STANDALONE` + `pgrep -P`；`04` 末尾重启 `fw3` + 看门狗每 30s 双模式 `ensure_container_fw` |
| 28 | 原生 IPv6 `table 200` 下一跳修复 | ✅ | `via fe80::2 dev veth-host onlink`，PC ping `2400:3200::1` 0% 丢包 |
| 29 | 标准 USB-PD 3.0 拓展坞切换与纯净内核回退 | ✅ | 换用标准 PD 坞原生握手 USB 3.2 Gen 1（5000 Mbps），Run #7 移除 `fix_oplus_warp_probe.patch` 与非 PD 临时脚本 |
| 30 | Magisk 安全模式防呆、ColorOS 14 OTA 拦截与无卡 LAN-only 启动 | ✅ | 等待 `boot_completed=1` 后再启动容器；三层可逆 OTA 拦截；无 SIM 先启 LAN/LuCI + 插卡 5 秒自动接管 5G IPv4/IPv6 `/64` |
| 31 | `r8152 v2.22.1-fix2` 满载防炸修复与 5V 供电 A/B 实测验收 | ✅ | Run #9（`6ea3898`）：LPM 拦截 + 32-bit DMA 禁 SG + TX/RX/Intr 统一 `-EPROTO` 复位 + 0 `WARN`；5V 充电头下 11 分钟 / 88.00 GB 满载压测 **0 错 / 0 丢包 / 0 复位** |
| 32 | 双向千兆性能调优（`tune_net_perf`）与原厂全核充电恢复 | ✅ | 移除独立降频/停充守护；GICv3 hwirq 豁免 `msm_irqbalance` + A78 `core_ctl` 防隔离 + IRQ→`cpu4` + RPS/RFS `cpu5,6` + 容器 `tcp_rmem`；60s 全双工实测 **1,765 Mbps 均速 / 峰值 1,804 Mbps**、**0.0000% IRQ 漂移**、满载 ping `5–8 ms` |

---

## 3. 关键决策记录

### D1：容器，而不是 VM / 整机固件

- 5G 基带依赖 Android RIL/QMI 与厂商 modem 固件；
- 保留 Android 才能继续用相机/显示/音频/WiFi/指纹；
- 容器共享内核，开销低；
- `PID_NS` 让 `procd` 安全当 PID 1。

### D2：最小 KABI 变更，而不是“功能全开”

- 99 个原厂 `.ko`、1,607 个符号 CRC 是硬约束；
- 只开 `PID_NS`、`DEVTMPFS`、`MACVLAN`、`IP6_NF_NAT`、`r8152` 等；
- 不开 `NF_TABLES` / `BRIDGE_NETFILTER` / `VLAN_8021Q` / `SYSVIPC` / `USER_NS`；
- 显式 `RELR=n`；
- 构建时 KABI 不匹配直接失败。

### D3：OpenWrt 21.02，而不是 23.05 / 24.10

- 内核 `NF_TABLES=n`；
- 22.03+ 默认 `fw4` + nftables，起不来；
- 21.02 是最后一个默认 `fw3` + iptables 的版本；
- 23.05 可以禁用 `fw4` 跑用户态，但属于可选实验；
- 24.10 改用 `apk`，脚本还要改。

### D4：5G 不直通，宿主做 WAN

- OpenWrt 没有 Android RIL/QMI 拨号栈；
- 直通 `rmnet_dataX` 也不能拨号；
- 正确模型：Android 负责数据连接，容器通过 veth + 宿主 NAT/策略路由出网。

### D5：内部 WiFi 不直通

- `qcacld-3.0` / `cnss2` 闭源厂商栈；
- AP 模式依赖厂商 `hostapd`、BDF、`cnss-daemon`；
- 移走 `wlan0/wlan2` 会打断 Android WiFi/热点，容器里也起不了 AP；
- 若需要 OpenWrt WiFi，用 USB WiFi 网卡 + 内核内置 upstream 驱动。

### D6：USB 网卡 netns 直通

- 容器拿到真实 LAN 口；
- 避免宿主在 LAN 侧再做一层 bridge/NAT；
- 容器内统一改名 `eth0`，配置简单。

### D7：单根目录 `/data/openwrt`

```text
/data/openwrt/{rootfs,scripts,packages,images,run,logs}
```

- 所有 OpenWrt 包、配置、脚本、镜像、状态、日志只放这里；
- Magisk 只保留 `service.d/00_openwrt.sh` 一个入口；
- 不再使用 `/data/adb/openwrt`、`/sdcard`、`/data/local/tmp` 存放运行文件。

### D8：原生 IPv6，而不是 NAT66

- 运营商 `/64` 同前缀共享；
- 宿主转发 + table 200/201 策略路由；
- 容器 `odhcpd` 发 RA；
- 无 NAT66、无 ULA。

### D9：时钟只允许 Android 管理

- 容器与 Android 共享内核和 `/dev`；
- OpenWrt 的 `sysfixtime` / `sysntpd` 会读写宿主 RTC，而本机 RTC 停在 1970；
- 因此容器内禁用所有 RTC/NTP 时间处理，并在 init 后把 `/dev/rtc0` 覆盖为 `/dev/null`；
- Android `auto_time=1` + `ntp_server=ntp.aliyun.com` 负责校时；
- 详见 [`TIME_NOTES.md`](TIME_NOTES.md)。

### D10：标准 USB-PD 拓展坞 + `r8152 v2.22.1-fix2` + 5V 固定供电

- Magisk 默认以 BusyBox ash 独立模式（`ASH_STANDALONE=1`）运行 `service.d`，必须在 `00_openwrt.sh`、`service_openwrt_autorun.sh`、`04` 三层清除 `ASH_STANDALONE` 并重执 `/system/bin/sh`；并等待 `sys.boot_completed=1` 后再启动容器，防止早启动重启踩中 Magisk 安全模式；
- 最终采用**标准 USB-PD 3.0 拓展坞**原生握手 USB 3.2 Gen 1（5000 Mbps）与 `[sink]` 边充边用，回退了早期针对非 PD 5V 坞的 `fix_oplus_warp_probe.patch` 与极性强制逻辑，保持 OnePlus 原厂内核源码 100% 干净；
- 针对 SM8350 5.4 + RTL8153B 长时间满载 TX 死锁（`Tx status -71` / `Cannot do DMA >4GB` / RX 1,621 URBs/s 静默假死），仅在 `drivers/r8152/r8152.c` 落位 0-KABI 修复（**`v2.22.1-fix2`**，Run #9）：遵守 `USB_QUIRK_NO_LPM` / `!lpm_capable`、32-bit DMA / `xhci_align_td` 禁 SG（默认 `sg_en=disable`）、TX/RX/Intr 统一单次 `-EPROTO` 自动复位（150ms–2s 恢复）、收敛 `ocp_*` `WARN_ON_ONCE`；
- 经 9V PD / 纯电池 / 5V 固定供电三组严格 A/B 压测验证：**5V 固定供电充电头**可彻底消除 9V PD 升/降压纹波对 USB 3.0 差分线的串扰（连续 11 分钟 / 88.00 GB 满载 **0 错 / 0 复位**、机身低温），为 24/7 CPE 最优供电方案（显著优于 9V PD 与高发热无线充）。

### D11：双向千兆调优（`tune_net_perf`）与保留原厂全核充电

- 2026-12-29 按用户需求移除早期独立的 CPU 降频/停充守护脚本，系统保持原厂全部 8 核全频在线与正常充电（仅保留可选 `05_headless_power_control.sh`）；
- 为在不改内核的前提下跑满千兆双向全双工，`04` 与 `autorun` 内置幂等 `tune_net_perf()`（启动、`attach_lan_inplace()` 热挂、30s 周期巡检均生效）：
  1. 动态读取 `/proc/interrupts` 中 USB3 xHCI 的 `virq` 与 GICv3 `hwirq`（`msm_irqbalance` 的 `IGNORED_IRQ=` 解析 GIC hwirq，非 Linux virq），带 `u:object_r:vendor_configs_file:s0` 标签与 `/proc/mounts` 防叠加守卫 bind-mount `/data/openwrt/run/msm_irqbalance.conf` 到 `/vendor/etc/msm_irqbalance.conf`，仅变更时重启 `vendor.msm_irqbalance`；
  2. 先置 `cpu4/core_ctl/{max_cpus,min_cpus}=3` 抵抗 ColorOS 熄屏对 A78 的隔离，再将 USB3 xHCI IRQ 绑核至 A78 `cpu4`（`smp_affinity=10`），并在 `veth-host`/`veth-owrt`/`eth0` 开启 RPS/RFS（`rps_cpus=60` 指向 A78 `cpu5,6`、`rps_flow_cnt=4096`、`rps_sock_flow_entries=32768`、`flow_limit_cpu_bitmap=60`、`netdev_budget=600`、`netdev_max_backlog=2000`），保持 `rx-usecs=15` 与 BQL `limit_min=0` 不变；
  3. 仅在容器 netns 设置 `net.ipv4.tcp_rmem="4096 131072 524288"`（保持 Android 宿主 5G WAN 的 `524288 1048576 8808040` 不变），消除千兆 LAN 40–55 ms bufferbloat；60 秒全双工实测 **1,765 Mbps 均速（峰值 1,804 Mbps）**、**0.0000% IRQ 漂移**、满载 ping **`5–8 ms`（均值 `6 ms`）**。

---

## 4. 硬件与外设

| 设备 | 要求 | 当前状态 |
| :--- | :--- | :--- |
| 手机 | 一加 9 Pro LE2120，OOS 14 | ✅ |
| USB-C 扩展坞 | 标准 **USB-PD 3.0（支持 `PR_SWAP`）** + USB 3.0 | ✅ 已切换并通过满载压测 |
| USB 网卡 | RTL8156B/BG（2.5G）或 RTL8153B（1G） | 1G（`0bda:8153` `310d`，5 Gbps）已通过 88 GB 零错压测；2.5G 冷启动待复验 |
| 充电头 | **5V 固定供电（5V2A/5V3A）推荐** | ✅ 实测 0 纹波干扰、0 复位、不掉电、低温 |
| 散热 | 可选 | 建议长期运行加 |

> 强烈推荐使用 **标准 USB-PD 扩展坞 + 5V 固定供电充电头**（避免非标准 VOOC/WARP 直充头、非 PD 5V 坞、9V 高纹波 PD 充及高发热无线充）。

---

## 5. 工具箱（实际文件）

| 文件 | 用途 |
| :--- | :--- |
| `scripts/01_backup_partitions.sh` | 备份 boot/vendor_boot/dtbo/modem 等关键分区 |
| `scripts/01b_full_backup_all_partitions.sh` | 117 分区全量备份 |
| `scripts/02_patch_kernel_config.py` | 内核配置合入 |
| `scripts/03_setup_openwrt_rootfs.sh` | 解压/适配 rootfs |
| `scripts/04_start_openwrt_and_network.sh` | 启动容器（支持无卡 LAN-only）、netns 直通、veth、NAT、IPv6、`fw3` 重启、`tune_net_perf` 调优 |
| `scripts/05_headless_power_control.sh` | 可选无头化精简（关屏幕/多媒体服务 + `wake_lock`） |
| `scripts/06_android_functional_test.sh` | Android 功能/命名空间测试 |
| `scripts/06_restore_gui.sh` | 恢复图形界面 |
| `scripts/verify_kabi_crc.py` | 1,607 符号 CRC 闸门 |
| `service_openwrt_autorun.sh` | 开机自启（无卡 LAN-only + 5s 自动 5G 接管）+ 5 秒快速看门狗（`attach_lan_inplace` 原地热挂）+ 30 秒周期检查（WAN / IPv6 刷新 / `fw3` 自愈 / `tune_net_perf` 幂等巡检） |

---

## 6. 验收标准

### 必须通过

- [x] `uname -r` = `5.4.254-qgki-gd2a1055adeb0`（CI Run #9 `#1 SMP PREEMPT Mon Dec 28 13:22:48 UTC 2026`，内置 `r8152 v2.22.1-fix2`）
- [x] KABI 1,607/1,607；开机实载 61 个原厂模块，零符号冲突
- [x] 指纹（`fps_hal=running`）/ 显示 / 音频 / 相机 / WiFi / 5G 正常，Magisk `31.1:MAGISK:R`
- [x] `unshare -p -f` 内 PID=1
- [x] 容器 `procd` / `dnsmasq` / `dropbear` / `odhcpd` / `fw3` 运行（单 `procd`，0 泄漏；无 SIM 卡也可正常启动 LAN/LuCI，插卡 5 秒自动接管 5G IPv4/原生 IPv6）
- [x] PC 通过 USB 网卡获得 `192.168.2.x`
- [x] LuCI 中文可访问（PC `http://192.168.2.1/` 与手机浏览器 `http://10.200.1.2/`）
- [x] IPv4 出口正常（`223.5.5.5` 0% 丢包）
- [x] IPv6 原生 `/64` 正常（`table 200` `via fe80::2 onlink`，`2400:3200::1` 0% 丢包，重拨自动刷新）
- [x] 原厂全 8 核全频在线与正常充电（独立降频/停充守护已按用户需求移除），等待 `boot_completed=1` 后拉起容器
- [x] 拔 USB 数据线、接标准 USB-PD 扩展坞 + 千兆网卡（RTL8153B `0bda:8153`，USB 3.2 Gen 1 5 Gbps），免手操冷启动通过
- [x] `r8152 v2.22.1-fix2` + 5V 固定供电连续 11 分钟 / **88.00 GB** 满载压测（915 Mbps TX / 1.2 Gbps 均衡双向）**零错误、零丢包、零复位、零 `WARNING`**
- [x] `tune_net_perf()` 60 秒连续全双工满载压测：**1,765 Mbps 均速（863 RX + 902 TX，峰值 1,804 Mbps / 93.7% GbE 全双工）**、**0.0000% IRQ 漂移**、满载 ping **`5–8 ms`（均值 `6 ms`）**、0 复位/0 新 AVC

### 待通过

- [ ] 插 2.5G 网卡（RTL8156B/BG）冷启动免手操复验
- [ ] 连续运行 24–72 小时无断流/内存泄漏

---

## 7. 剩余工作

| 优先级 | 事项 | 说明 |
| :---: | :--- | :--- |
| P0 | 2.5G 网卡冷启动复验与 24–72h 耐力测试 | 千兆（RTL8153B）在 Run #9 `v2.22.1-fix2` + 5V 供电下已完成 88 GB 零错压测；2.5G（RTL8156B/BG）冷启动与长稳测试待验收 |
| P1 | 23.05.5 + 禁用 fw4 旁路测试 | 不重编内核 |
| P2 | AG / Clash 部署 | 仅服务 USB LAN |
| P3 | USB WiFi 网卡 + 内置驱动 | 需要重编内核 |
| P4 | Android OTA KABI 复验自动化 | 先对比 CRC 再决定是否重编 |

---

## 8. 相关文档

- [`README.md`](README.md)：项目总览与架构
- [`README_BUILD.md`](README_BUILD.md)：构建/刷机/部署/排错
- [`TEST_REPORT.md`](TEST_REPORT.md)：测试与实验记录
- [`IPV6_NOTES.md`](IPV6_NOTES.md)：IPv6 设计与实测
- [`TIME_NOTES.md`](TIME_NOTES.md)：容器时钟/RTC 事故与修复
- [`RECOVERY_AND_ROLLBACK.md`](RECOVERY_AND_ROLLBACK.md)：备份与回滚
- [`AVB_DISABLED.md`](AVB_DISABLED.md)：AVB 关闭记录
