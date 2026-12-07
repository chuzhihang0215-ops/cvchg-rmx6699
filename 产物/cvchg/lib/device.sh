#!/system/bin/sh
# ============================================================================
# device.sh —— 本机适配层：机型档案 / 平台自检 / 首次恒压阈值校准
#
# 由 service.sh 在 boot_completed 之后、insmod 之前调用 device_bootstrap。
# 设计原则（针对非一加13机型，例如 realme RMX6699 / ColorOS 17）：
#   1. 机型与平台自检不通过 -> 直接不接管，充电完整交还原厂（不会写入任何 votable）。
#   2. 上游脚本里的 4560/4575 mV 是一加13（PJZ110）的标定值，未知电芯不得照搬：
#      首次运行按原厂 battery_log 的 fv_mv（满充电压，单芯口径）重算一组阈值，
#      只比原厂高 DEV_MAX_RAISE_MV（默认 60 mV），与上游"原厂 4500 -> 4560"的量级一致。
#   3. 读不到 fv_mv 就不校准，保留安装包里的保守基线（4450 mV 级别），宁慢勿险。
#
# 依赖：调用前必须已 . "$MODDIR/lib/common.sh"（提供 VOT/HEADFILE/CONTENTFILE/
#       read_battery_log/conf_update_keys/is_num/log 等）。
# ============================================================================

: "${DEV_PROFILE_MARKER:=$MODDIR/logs/.device_profile}"
: "${DEV_MAX_RAISE_MV:=60}"     # 相对原厂 fv 的最大抬升（mV）
: "${DEV_FV_MIN:=4000}"         # 可信 fv 下限（单芯 mV）
: "${DEV_FV_MAX:=4700}"         # 可信 fv 上限（单芯 mV）

DEV_PROFILE=""
DEV_MODEL=""
DEV_DEVICE=""
DEV_ROM=""
DEV_SOC=""
DEV_KREL=""
DEV_MSG=""
_dev_fv=""

dev_log() {
    echo "[$(log_ts)] $*"
}

dev_getprop() {
    getprop "$1" 2>/dev/null | tr -d '\r\n'
}

dev_kernel_release() {
    [ -r /proc/version ] || return 1
    awk '{print $3; exit}' /proc/version 2>/dev/null
}

# 机型 -> 档案名。只认明确机型；其余一律 generic_oplus（走保守校准路径）。
dev_detect() {
    DEV_MODEL=$(dev_getprop ro.product.model)
    DEV_DEVICE=$(dev_getprop ro.product.device)
    DEV_ROM=$(dev_getprop ro.build.version.oplusrom)
    DEV_SOC=$(dev_getprop ro.board.platform)
    DEV_KREL=$(dev_kernel_release)

    case "$DEV_MODEL" in
        PJZ110|PJD110|CPH2653*|CPH2655*) DEV_PROFILE=oneplus13 ;;
        RMX6699*)                        DEV_PROFILE=realme_rmx6699 ;;
        *)                               DEV_PROFILE=generic_oplus ;;
    esac
    return 0
}

# oplus 充电框架自检：votable + battery_log + usb online 三件套齐全才允许接管
dev_platform_check() {
    local v
    for v in UFCS_CURR PPS_CURR CHG_DISABLE UFCS_DISABLE VOOC_DISABLE; do
        [ -d "$VOT/$v" ] || { DEV_MSG="votable_missing:$v"; return 1; }
    done
    [ -r "$HEADFILE" ] || { DEV_MSG="battery_log_head_missing"; return 1; }
    [ -r "$CONTENTFILE" ] || { DEV_MSG="battery_log_content_missing"; return 1; }
    [ -e "$USB_ONLINE_FILE" ] || { DEV_MSG="usb_online_missing"; return 1; }
    return 0
}

# 读原厂满充电压（battery_log 第 11 列 fv_mv，单芯口径）
dev_read_fv() {
    local _f1 _f2 _f3 _f4 _f5 _f6 _f7 _f8 _f9 _f10 _f11 _f12
    _dev_fv=""
    read_battery_log || return 1
    IFS='|' read -r _f1 _f2 _f3 _f4 _f5 _f6 _f7 _f8 _f9 _f10 _f11 _f12 <<EOF
$_blog
EOF
    _dev_fv=$_f11
    is_num "$_dev_fv" || { _dev_fv=""; return 1; }
    [ "$_dev_fv" -ge "$DEV_FV_MIN" ] && [ "$_dev_fv" -le "$DEV_FV_MAX" ] || { _dev_fv=""; return 1; }
    return 0
}

# 首次运行校准（幂等：同 profile + 同 fv 不重复写）
dev_calibrate() {
    local fv target pps warn stop vmax red fs _mp _mf _mk

    if [ "$DEV_PROFILE" = "oneplus13" ]; then
        dev_log "CALIB profile=oneplus13 keep upstream calibration (no change)"
        return 0
    fi
    if ! dev_read_fv; then
        dev_log "CALIB_SKIP fv=NA profile=$DEV_PROFILE -> keep shipped safe baseline"
        return 2
    fi
    fv=$_dev_fv

    if [ -f "$DEV_PROFILE_MARKER" ]; then
        read -r _mp _mf _mk < "$DEV_PROFILE_MARKER" 2>/dev/null
        if [ "$_mp" = "$DEV_PROFILE" ] && [ "$_mf" = "$fv" ]; then
            dev_log "CALIB_SKIP already calibrated profile=$DEV_PROFILE fv=$fv"
            return 0
        fi
    fi

    target=$((fv + DEV_MAX_RAISE_MV))
    [ "$target" -gt 4560 ] && target=4560
    [ "$target" -lt 4300 ] && target=4300

    pps=$((target - 10))
    warn=$((target - 60))
    stop=$((target - 30))
    vmax=$((target + 5))
    red=$((target + 10))
    fs=$((target + 15))

    if ! conf_update_keys \
        "SETPOINT=$target" \
        "PPS_SETPOINT=$pps" \
        "FV_TARGET=$target" \
        "WARN_ZONE=$warn" \
        "STOP_ZONE=$stop" \
        "VOLT_MAX=$vmax" \
        "HARD_RED=$red" \
        "FAILSAFE=$fs" \
        "VBAT_CV_ONLY=$target"; then
        dev_log "CALIB_FAIL profile=$DEV_PROFILE fv=$fv (conf write failed) -> keep baseline"
        return 2
    fi

    printf '%s %s %s\n' "$DEV_PROFILE" "$fv" "$DEV_KREL" > "$DEV_PROFILE_MARKER" 2>/dev/null
    dev_log "CALIB profile=$DEV_PROFILE fv=$fv setpoint=$target pps=$pps wanderr=$warn stop=$stop voltmax=$vmax hardred=$red failsafe=$fs (raise=+$((target - fv))mV)"
    return 0
}

# 入口：识别 + 自检 + 校准。返回 1 表示本机不具备接管条件（调用方应安全退出）
device_bootstrap() {
    local try=0
    dev_detect
    dev_log "DEVICE profile=${DEV_PROFILE:-?} model=${DEV_MODEL:-?} device=${DEV_DEVICE:-?} rom=${DEV_ROM:-?} soc=${DEV_SOC:-?} kernel=${DEV_KREL:-?}"
    # 开机早期节点可能还没就绪：最多重试 5 次（间隔 2s），避免误判为不支持机型
    while [ "$try" -lt 5 ]; do
        dev_platform_check && break
        try=$((try + 1))
        [ "$try" -lt 5 ] && sleep 2
    done
    if ! dev_platform_check; then
        dev_log "DEVICE_CHECK_FAIL ${DEV_MSG:-unknown}"
        return 1
    fi
    dev_log "DEVICE_CHECK_OK votables/battery_log/usb_online all present"
    dev_calibrate
    return 0
}

# 内核模块加载结果留痕：没加载上就走纯用户态（钩子不可用），但恒压调流仍然工作
dev_ko_report() {
    if cvchg_loaded; then
        rm -f "$MODDIR/logs/.ko_fail" 2>/dev/null
        dev_log "KO_LOADED kernel=${DEV_KREL:-?} hooks available"
        return 0
    fi
    : > "$MODDIR/logs/.ko_fail" 2>/dev/null
    dev_log "KO_FAIL cvchg.ko 未加载（内核 ${DEV_KREL:-?} 与编译 vermagic/CRC 不匹配）-> 仅用户态恒压，ladder/warm/pdo/full 钩子不可用"
    return 1
}
