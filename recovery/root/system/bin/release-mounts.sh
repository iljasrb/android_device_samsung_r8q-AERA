#!/system/bin/sh
# Hand the vendor partition back to the ROM installers.
#
# Stop WLAN and detach its firmware mounts before releasing any mounts at
# /vendor. The installer can then mount the Android vendor partition there.
#
# Trigger: setprop aera.release.mounts 1
LOG=/tmp/release-mounts.log
: > "$LOG"
# Clear the completion flag before starting, so an install that races this
# script cannot mistake a previous release for the current one.
setprop aera.mounts.released 0
log() {
    echo "release-mounts: $*" >> "$LOG"
    echo "release-mounts: $*" > /dev/kmsg 2>/dev/null
}

for svc in wlan-bootstrap clock-sync wpa_supplicant macloader cnss-daemon qrtr-ns; do
    setprop ctl.stop "$svc"
done

# The bootstrap can still have a child writing to /dev/wlan when init is
# stopping its service. Release the mounts only after the services stop.
for svc in wlan-bootstrap clock-sync wpa_supplicant macloader cnss-daemon qrtr-ns; do
    attempt=0
    while :; do
        case "$(getprop "init.svc.$svc")" in
            ''|stopped) break ;;
        esac
        if [ "$attempt" -ge 5 ]; then
            log "$svc did not stop"
            exit 1
        fi
        sleep 0.1
        attempt=$((attempt + 1))
    done
done

vendor_mounts() {
    awk '$2 ~ /^\/vendor(_dlkm)?(\/|$)/ || $2 == "/tmp/apnhlos" {print $2}' /proc/mounts
}

# Unmount children first. A lazy detach frees the mount point when a crypto
# service still has a file open there.
for mnt in $(vendor_mounts | sort -r); do
    if umount "$mnt" 2>>"$LOG" || umount -l "$mnt" 2>>"$LOG"; then
        log "released $mnt"
    fi
done

remaining="$(vendor_mounts)"
if [ -n "$remaining" ]; then
    log "still mounted: $remaining"
    exit 1
fi

setprop aera.mounts.released 1
