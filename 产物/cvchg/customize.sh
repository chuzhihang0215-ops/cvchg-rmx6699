#!/system/bin/sh
SKIPUNZIP=0
_ver=$(awk -F= '$1=="version"{print $2; exit}' "$MODPATH/module.prop" 2>/dev/null | tr -d '\r ')
[ -n "$_ver" ] || _ver="cvchg"
ui_print "- 恒压充电模块 ${_ver} UFCS、PPS 多协议恒压充电加速（realme RMX6699 / ColorOS 17 适配版）"
ui_print "- 支持 UFCS、PPS 协议自适应功率恒压充电加速，智能温控，充电协议控制，充电曲线记录"
ui_print "- 新增实时开关：WebUI 总览页可一键停/启接管（或 KernelSU 模块「操作」按钮），即时生效"

_dev_model=$(getprop ro.product.model 2>/dev/null | tr -d '\r ')
_dev_krel=$(awk '{print $3; exit}' /proc/version 2>/dev/null)
ui_print "- 检测到机型: ${_dev_model:-未知}  内核: ${_dev_krel:-未知}"
case "$_dev_model" in
    RMX6699*|PJZ110*|CPH2653*|CPH2655*)
        ui_print "- 机型在适配清单内，开机后将按原厂满充电压自动校准恒压阈值" ;;
    *)
        ui_print "- 警告: 非 RMX6699/PJZ110 机型，开机自检不通过会放弃接管（交还原厂充电）" ;;
esac

_modpath_norm=${MODPATH%/}
if [ -n "$_modpath_norm" ] && [ "$_modpath_norm" != "/data/adb/modules/cvchg" ]; then
    if [ -f /data/adb/modules/cvchg/cvchg.conf ]; then
        ui_print "- 保留已有配置: cvchg.conf"
        cp -af /data/adb/modules/cvchg/cvchg.conf "$MODPATH/cvchg.conf"
    fi
    if [ -d /data/adb/modules/cvchg/logs ]; then
        ui_print "- 保留历史日志与充电记录: logs/"
        mkdir -p "$MODPATH/logs"
        cp -af /data/adb/modules/cvchg/logs/. "$MODPATH/logs/" 2>/dev/null
        # 清理瞬态锁与运行期状态文件，保留 cvchg.log* 与全部 .csv/.csv.gz
        rm -rf "$MODPATH/logs/.cvchg.lock" \
               "$MODPATH/logs/.service.lock" \
               "$MODPATH/logs/.conf.lock" \
               "$MODPATH/logs"/.*.lock.stale.* 2>/dev/null
        rm -f "$MODPATH/logs/.ht_hold" \
              "$MODPATH/logs/.thermal" \
              "$MODPATH/logs/.state" \
              "$MODPATH/logs/.shell_inject" \
              "$MODPATH/logs/.thermal.tmp."* \
              "$MODPATH/logs/.state.tmp."* 2>/dev/null
    fi
fi

set_perm_recursive "$MODPATH/bin" 0 0 0755 0755
[ -f "$MODPATH/bin/cvchg.ko" ] && set_perm "$MODPATH/bin/cvchg.ko" 0 0 0644
[ -d "$MODPATH/lib" ] && set_perm_recursive "$MODPATH/lib" 0 0 0755 0644
[ -d "$MODPATH/webroot" ] && set_perm_recursive "$MODPATH/webroot" 0 0 0755 0644
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/post-fs-data.sh" 0 0 0755
[ -f "$MODPATH/action.sh" ] && set_perm "$MODPATH/action.sh" 0 0 0755
[ -f "$MODPATH/uninstall.sh" ] && set_perm "$MODPATH/uninstall.sh" 0 0 0755
set_perm "$MODPATH/cvchg.conf" 0 0 0644
