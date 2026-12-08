#!/system/bin/sh
# ============================================================================
# action.sh —— KernelSU 模块「操作」按钮：一键切换实时接管开关
#   等价于 WebUI 总览页的「实时接管开关」，关闭后立即交还原厂充电，
#   开启后无需重启/重插，插着电会立刻重新接管。
# ============================================================================
case "$0" in
    */*) _adir=${0%/*} ;;
    *)   _adir=. ;;
esac
MODDIR=$(cd "$_adir" 2>/dev/null && pwd)
[ -f "$MODDIR/lib/common.sh" ] || MODDIR=/data/adb/modules/cvchg
[ -f "$MODDIR/lib/common.sh" ] || { echo "找不到模块文件: $MODDIR"; exit 1; }

. "$MODDIR/lib/common.sh"

if conf_enabled; then
    next=0
else
    next=1
fi

out=$(sh "$MODDIR/bin/webui.sh" set_enable "$next" 2>&1)
case "$out" in
    *RESULT=ok*)
        if [ "$next" = "1" ]; then
            echo "cvchg 接管：已开启（插电即刻接管，无需重插）"
        else
            echo "cvchg 接管：已关闭（立即交还原厂，插电也不再接管）"
        fi
        echo "状态已写入 cvchg.conf（ENABLE=$next），重启后保持。"
        ;;
    *)
        echo "切换失败："
        echo "$out"
        exit 1
        ;;
esac
