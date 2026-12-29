# 救砖与紧急回滚手册

> 设备：OnePlus 9 Pro / `lemonadep` / LE2120
> 当前固件：`LE2120_14.0.0.1901`
> 前提：Bootloader 已解锁、AVB 已关闭、Magisk 31.1（`31.1:MAGISK:R`）
> 原则：**先判断故障在哪一层，不要一上来就全量刷机。**

---

## 0. 故障分层

| 层级 | 现象 | 处理 |
| :--- | :--- | :--- |
| **Level 0** | Android 正常，只是 OpenWrt 容器/LAN/WAN 不正常 | 不刷机，停自启、修脚本/rootfs |
| **Level 1** | 刷内核后卡第一屏、无限重启 | Fastboot 刷回原厂 Magisk boot |
| **Level 2** | 能开机但 WiFi/5G/相机异常 | 恢复 `vendor_boot` / `dtbo` / `modemst` / `fsg` / `persist` |
| **Level 3** | 黑屏、进不了 Fastboot | 9008 EDL + MSM Download Tool |

---

## 1. 备份与镜像清单

### 1.1 外部备份集（用户工作区外保管）

> 原始 117 分区备份、合并恢复集、官方固件解包与初始原厂 Root boot 均由用户在**工作区外**独立保管，不再留存于本仓库目录内（原工作区临时旧备份 `.img` 已清理）。下文命令中的 `$backup` 表示你的外部备份根目录。

| 文件夹（外部备份） | 内容 | 用途 |
| :--- | :--- | :--- |
| `full_backup_LE2120_14.0.0.1901/` | 手机原始 117 分区 + `by-name.txt` / `getprop.txt` / `FILELIST.txt` / `SHA256SUMS.txt` | 原始证据、phone-only 分区来源 |
| `backup_merged_LE2120_14.0.0.1901/` | 117 分区最终恢复集：60 个物理分区用官方镜像，57 个 phone-only 来自手机；附 `MANIFEST.md` + `SHA256SUMS.txt` | **恢复时优先用这一套** |
| `firmware_LE2120_14.0.0.1901/` | 官方 OTA 解包的 43 个镜像 | 构建/对比，不是完整备份 |

### 1.2 当前 boot 镜像

| 文件 | 位置 | 内容 | SHA256 |
| :--- | :--- | :--- | :--- |
| `artifacts/kernel_run9/new-boot-custom-v7-magisk31.1.img` | 本地工作区（当前活跃产物，201,326,592 B） | Magisk 31.1 ramdisk + 自定义内核 Run #9（build `52303125614`，纯净原厂树 + `r8152 v2.22.1-fix2`） | `4fe194accf6400497ab8041543888f3771bca5a62de3aed0f5f57f6f4c650efa` |
| `<你的外部备份路径>\stock_magisk_boot.img` | 外部备份 | 原厂内核 + 初始 Magisk Root（原厂回滚基准） | 见外部备份校验记录 |
| `<你的外部备份路径>\firmware_LE2120_14.0.0.1901\boot.img` | 外部备份 | 官方原厂 boot（未 Root） | 见官方包 |

### 1.3 快速工具

- Fastboot：`.tmp/platform-tools-34/platform-tools/fastboot.exe`（**刷 vbmeta 必须用 34.0.4**，37.0.0 的 `--disable-verity` 有回归 bug）
- ADB：`C:\Users\<你>\AppData\Local\Android\Sdk\platform-tools\adb.exe`
- 9008：高通 USB 驱动 + LE2120 MSM Download Tool（需自行准备）

---

## 2. Level 0：只坏 OpenWrt

Android 能正常开机、能进系统，只是容器/LAN/WAN 异常。

### 2.1 先停自启，防止反复重启

```bash
adb shell su -c "touch /data/openwrt/disable_autorun"
adb shell su -c "rm -f /data/adb/service.d/00_openwrt.sh"
adb reboot
```

`disable_autorun` 只是让看门狗空转；删掉 `00_openwrt.sh` 才是彻底停自启。

### 2.2 看日志

```bash
adb shell su -c "tail -50 /data/openwrt/logs/autorun.log"
adb shell su -c "tail -50 /data/openwrt/logs/init.log"
```

### 2.3 时间被改回 1970

如果只是时间问题，不要刷机：

```bash
adb shell su -c "rm -f /data/openwrt/rootfs/etc/rc.d/*sysfixtime"
adb shell su -c "rm -f /data/openwrt/rootfs/etc/rc.d/*sysntpd"
adb shell su -c "sed -i 's|hwclock -u --systz|# hwclock -u --systz|' /data/openwrt/rootfs/etc/init.d/system"
adb shell su -c "sh /data/openwrt/scripts/04_start_openwrt_and_network.sh"
```

Android 侧：

```bash
adb shell su -c "settings put global auto_time 1"
adb shell su -c "settings put global ntp_server ntp.aliyun.com"
adb shell cmd network_time_update_service force_refresh
```

完整修复与验证见 [`TIME_NOTES.md`](TIME_NOTES.md)。

### 2.4 重新部署 rootfs

> `03` 会 **清空** `/data/openwrt/rootfs`。先备份配置：
```bash
adb shell su -c "cp -a /data/openwrt/rootfs/etc/config /data/openwrt/config_backup"
adb shell su -c "cp -a /data/openwrt/rootfs/etc /data/openwrt/etc_backup"
```

然后：

```bash
adb shell su -c "sh /data/openwrt/scripts/03_setup_openwrt_rootfs.sh"
adb shell su -c "sh /data/openwrt/scripts/04_start_openwrt_and_network.sh"
```

恢复自启（注意必须清掉 Magisk BusyBox ash 的 `ASH_STANDALONE`，交给 `/system/bin/sh`）：

```bash
adb shell su -c "printf '#!/system/bin/sh\nunset ASH_STANDALONE\nexec /system/bin/sh /data/openwrt/scripts/service_openwrt_autorun.sh\n' > /data/adb/service.d/00_openwrt.sh"
adb shell su -c "chmod 755 /data/adb/service.d/00_openwrt.sh"
adb shell su -c "rm -f /data/openwrt/disable_autorun"
```

### 2.5 扩展坞 USB 网卡 / 容器 `fw3` / ColorOS OTA 拦截快速排查

- **手机浏览器打不开 `http://10.200.1.2/` 或 PC 无外网**：确认容器 `fw3` 规则存在（看门狗每 30 秒，即 5 秒循环的第 6 拍，会在全模式下自动自愈）：
  ```bash
  adb shell su -c "P=\$(cat /data/openwrt/run/container.pid); /data/adb/magisk/busybox nsenter -t \$P -m -u -n -p -- /system/bin/chroot /data/openwrt/rootfs /bin/sh -c 'export PATH=/usr/sbin:/usr/bin:/sbin:/bin; iptables -t nat -S zone_wan_postrouting; iptables -S zone_wan_input'"
  ```
- **拓展坞热插拔或供电切换后 `eth0` 未立即出现**：5 秒看门狗检测到宿主出现 `eth0` 后会自动执行 `attach_lan_inplace()` 原地热挂进 OpenWrt netns（不重启 `procd`、不断 `10.200.1.2`，并自动重新执行 `tune_net_perf()`；仅在失败时回退 `04` 重启）。若大流量偶发 USB 3.0 链路抖动，`r8152 v2.22.1-fix2` 会在 150 ms–2 秒内自动完成 USB 复位；24/7 长期部署推荐搭配 **5V 固定供电充电头** 消除 9V PD 纹波干扰。
- **双向吞吐异常或需临时还原 `msm_irqbalance.conf`**：看门狗每 30 秒会自动幂等维护 USB3 xHCI GICv3 hwirq 豁免、A78 `core_ctl` 防隔离、`IRQ → cpu4`、RPS/RFS 与容器 `tcp_rmem`。如需无痕还原原厂 `/vendor/etc/msm_irqbalance.conf`（仅内存 bind-mount，重启自动还原）：
  ```bash
  adb shell su -c "stop vendor.msm_irqbalance; umount /vendor/etc/msm_irqbalance.conf; start vendor.msm_irqbalance"
  ```
- **ColorOS 14 OTA 拦截回退（如需恢复系统更新检查）**：
  ```bash
  adb shell su -c "pm enable com.oplus.ota; pm enable com.oplus.upgradeguide; pm enable com.oplus.sau"
  # 并从 /data/adb/modules/hosts/system/etc/hosts 删除 # BEGIN OPLUS OTA BLOCK ~ # END OPLUS OTA BLOCK 区块
  ```

---

## 3. Level 1：内核卡开机

### 3.1 进 Fastboot

1. 长按电源 + 音量减，强制关机；
2. 关机后长按 **音量加 + 音量减 + 电源**，进入 Fastboot；
3. 连接电脑，确认：

```powershell
$fb = ".tmp\platform-tools-34\platform-tools\fastboot.exe"
& $fb devices
& $fb getvar current-slot
```

### 3.2 刷回原厂 Magisk boot

先将 `$backup` 指向你的外部备份目录。当前活动槽是 `a` 时：

```powershell
$backup = "<你的外部备份路径>"
& $fb flash boot_a "$backup\stock_magisk_boot.img"
& $fb reboot
```

如果 `current-slot` 是 `b`：

```powershell
& $fb flash boot_b "$backup\stock_magisk_boot.img"
& $fb reboot
```

这会恢复原厂内核 + Magisk，**不动数据分区**。

### 3.3 恢复自定义内核（Run #9）

```powershell
& $fb flash boot_a artifacts\kernel_run9\new-boot-custom-v7-magisk31.1.img
& $fb reboot
```

### 3.4 完全没有 Root 的原厂 boot

```powershell
& $fb flash boot_a "$backup\firmware_LE2120_14.0.0.1901\boot.img"
& $fb reboot
```

缺点：Magisk 丢失，需要重新用 Magisk App 修补 boot 再刷入。

---

## 4. Level 2：WiFi / 5G / 相机异常

如果内核能开机，但 `vendor_boot` / `dtbo` / 基带校准被破坏，恢复以下分区。

> **只刷自己手机的备份。** `modemst1`、`modemst2`、`fsg`、`persist` 包含 IMEI / 射频校准 / 传感器校准，刷错别人的会变砖或丢 IMEI。

### 4.1 恢复启动相关

```powershell
$backup = "<你的外部备份路径>"
& $fb flash vendor_boot_a "$backup\backup_merged_LE2120_14.0.0.1901\vendor_boot_a.img"
& $fb flash dtbo_a "$backup\backup_merged_LE2120_14.0.0.1901\dtbo_a.img"
& $fb reboot
```

### 4.2 恢复基带 / 校准（谨慎）

```powershell
& $fb flash modem_a "$backup\backup_merged_LE2120_14.0.0.1901\modem_a.img"
& $fb flash modemst1 "$backup\backup_merged_LE2120_14.0.0.1901\modemst1.img"
& $fb flash modemst2 "$backup\backup_merged_LE2120_14.0.0.1901\modemst2.img"
& $fb flash fsg "$backup\backup_merged_LE2120_14.0.0.1901\fsg.img"
& $fb reboot
```

`persist` 一般不要动；只有传感器/指纹校准确实损坏时才考虑：

```powershell
& $fb flash persist "$backup\backup_merged_LE2120_14.0.0.1901\persist.img"
```

### 4.3 验证

```bash
adb shell getprop gsm.sim.state
adb shell getprop ro.boot.verifiedbootstate
adb shell dumpsys fingerprint | head
adb shell su -c "dmesg | grep -iE 'wlan|modem|fingerprint' | tail -30"
```

---

## 5. Level 3：黑屏 / 进不了 Fastboot（9008 EDL）

1. 电脑安装 **Qualcomm USB Driver**；
2. 打开 **MSM Download Tool**（LE2120 国行对应版本）；
3. 手机完全关机；
4. 按住 **音量加 + 音量减**，插 USB；
5. 设备管理器出现 `Qualcomm HS-USB QDLoader 9008 (COMx)`；
6. MSM 工具点 `Start`，等待 3–5 分钟；
7. 手机自动重启。

> EDL 会重写底层分区，**数据会丢**；但 117 分区备份仍在电脑上，可之后恢复关键分区。

---

## 6. A/B 槽位与 AVB

### 6.1 槽位

```powershell
& $fb getvar current-slot
```

- 当前使用 `a` 槽；
- `boot_b` / `vendor_boot_b` / `dtbo_b` 未作为主验证对象；
- 切槽不会自动恢复数据，只是换一套 boot/vendor_boot。

### 6.2 AVB

当前 `vbmeta_a` flags = `0x3`（verification + hashtree 关闭）。OTA 会覆盖 `vbmeta_a`，恢复 AVB。

重新关闭：

```powershell
$backup = "<你的外部备份路径>"
& $fb --disable-verity --disable-verification flash vbmeta_a "$backup\firmware_LE2120_14.0.0.1901\vbmeta.img"
```

恢复官方：

```powershell
& $fb flash vbmeta_a "$backup\backup_merged_LE2120_14.0.0.1901\vbmeta_a.img"
```

> **不要在 vbmeta 被修改的情况下重新锁 Bootloader。** 先刷回官方 vbmeta，再回锁。

---

## 7. 校验备份完整性

在你的外部备份目录（Windows PowerShell 没有 `sha256sum` 时可用 Python）：

```powershell
python -c "
import hashlib, pathlib
root = pathlib.Path(r'<你的外部备份路径>\backup_merged_LE2120_14.0.0.1901')
bad = []
for line in (root/'SHA256SUMS.txt').read_text().splitlines():
    if not line.strip(): continue
    want, name = line.split(None, 1)
    name = name.lstrip('*')
    h = hashlib.sha256()
    with open(root/name, 'rb') as f:
        for c in iter(lambda: f.read(8*1024*1024), b''): h.update(c)
    if h.hexdigest() != want: bad.append(name)
print('bad:', bad if bad else 'none')
"
```

Linux / Git Bash：

```bash
cd "<你的外部备份路径>/backup_merged_LE2120_14.0.0.1901"
sha256sum -c SHA256SUMS.txt
```

---

## 8. OTA 注意事项

1. OTA 会覆盖 `boot` 和 `vbmeta_a`；
2. 解锁 + Root 状态下 OTA 经常失败，通常要走完整固件 fastboot 刷入；
3. 刷完整固件会清数据（取决于是否 `-w`）；
4. 升级后先做 KABI 对比：
   - 全部匹配 → 只重打包/刷 boot；
   - 有不匹配 → 重编内核；
5. 不要直接锁回 Bootloader，除非确认所有分区都是官方签名状态。

---

## 9. 最小回滚口诀

```text
只坏 OpenWrt  → 停自启、看日志、重跑 03/04
刷内核不开机  → fastboot flash boot_a "<你的外部备份路径>\stock_magisk_boot.img"
WiFi/5G 异常  → 恢复 vendor_boot_a / dtbo_a / modemst1/2 / fsg
彻底黑屏      → 9008 EDL + MSM
```

只要外部保管的 117 分区备份和原厂 Root boot 在，手机可以救回来。
