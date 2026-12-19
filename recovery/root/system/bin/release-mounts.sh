#!/system/bin/sh
# Hand the vendor partition back to the ROM installers.
#
# Release the mounts under /vendor so the installer can mount the Android
# vendor partition there. The radio stays up on purpose: a package installed
# from the network share is read for the whole install, and stopping
# cnss-daemon drops the link mid-download. The core asks for a lazy release
# exactly so that running services keep their mappings, so detach the mounts
# and stop nothing.
#
# /tmp/apnhlos is left mounted: it is outside /vendor, the installer never
# looks there, and the radio's firmware symlinks resolve through it.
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

vendor_mounts() {
    awk '$2 ~ /^\/vendor(_dlkm)?(\/|$)/ {print $2}' /proc/mounts
}

# Children first. Lazy: a daemon or crypto service holding a file open there
# must not be able to block the release, and keeps its mapping afterwards.
for mnt in $(vendor_mounts | sort -r); do
    if umount -l "$mnt" 2>>"$LOG"; then
        log "released $mnt"
    else
        log "cannot release $mnt"
    fi
done

remaining="$(vendor_mounts)"
if [ -n "$remaining" ]; then
    log "still mounted: $remaining"
    exit 1
fi

setprop aera.mounts.released 1
