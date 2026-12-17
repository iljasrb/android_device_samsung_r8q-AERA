#!/system/bin/sh
# Use QTI for One UI lockscreen credentials and MDFPP for AOSP credentials.
# Lineage can advertise a stock fingerprint, and recovery publishes its own
# ro.hardware.gatekeeper, so identify One UI from the installed build props.

log_msg() {
    log -t gatekeeper_select "$*"
}

mount_partition() {
    # First-stage init or the partition manager creates these aliases.
    for block in "/dev/block/mapper/$1" "/dev/block/bootdevice/by-name/$1"; do
        [ -b "$block" ] || continue
        mount -t erofs -o ro "$block" "$probe" 2>/dev/null ||
            mount -t ext4 -o ro,noload "$block" "$probe" 2>/dev/null
        return $?
    done
    return 1
}

is_one_ui() {
    for props in "$1/system/build.prop" "$1/build.prop"; do
        [ -r "$props" ] && grep -q '^ro.build.version.oneui=' "$props" && return 0
    done
    return 1
}

gatekeeper=mdfpp
probe="$(mktemp -d /tmp/gatekeeper.XXXXXX)" || exit 1
trap 'rmdir "$probe"' EXIT

i=0
while [ ! -b /dev/block/mapper/system ] && [ ! -b /dev/block/bootdevice/by-name/system ] && [ "$i" -lt 30 ]; do
    sleep 0.1
    i=$((i + 1))
done

if grep -q ' /system_root ' /proc/mounts; then
    is_one_ui /system_root && gatekeeper=qti
elif mount_partition system; then
    is_one_ui "$probe" && gatekeeper=qti
    umount "$probe" || exit 1
else
    log_msg "installed system unavailable; using MDFPP"
fi

if [ "$gatekeeper" = qti ] && mount_partition vendor; then
    release="$(sed -n 's/^ro.vendor.build.version.release=//p' "$probe/build.prop" 2>/dev/null | head -n 1)"
    umount "$probe" || exit 1
    case "$release" in
        ''|*[!0-9.]*) ;;
        *) resetprop ro.build.version.release "$release" ||
            log_msg "could not set the One UI vendor release" ;;
    esac
fi

log_msg "selected gatekeeper: $gatekeeper"
setprop recovery.gatekeeper "$gatekeeper"
