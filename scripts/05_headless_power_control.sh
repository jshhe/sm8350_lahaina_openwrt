#!/system/bin/sh
# ==============================================================================
# 05_headless_power_control.sh
# 手机端执行：可选无头化精简服务（关闭屏幕背光与渲染/多媒体服务 + 唤醒锁）
# ==============================================================================

echo "[1/2] 彻底关闭屏幕背光与图形渲染..."
if [ -e "/sys/class/backlight/panel0-backlight/brightness" ]; then
    echo 0 > /sys/class/backlight/panel0-backlight/brightness
fi

# 停止渲染与无用多媒体服务
stop surfaceflinger 2>/dev/null || true
stop bootanim 2>/dev/null || true
stop audioserver 2>/dev/null || true
stop cameraserver 2>/dev/null || true
stop media 2>/dev/null || true
stop drm 2>/dev/null || true
stop bluetooth 2>/dev/null || true

echo "[2/2] 锁定内核唤醒锁（防止系统深度睡眠挂起软路由与网络）..."
echo "openwrt_router" > /sys/power/wake_lock

echo "[✓] 无头化精简完成！当前在线核心: $(cat /sys/devices/system/cpu/online)"
