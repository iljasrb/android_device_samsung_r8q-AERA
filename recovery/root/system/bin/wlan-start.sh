#!/system/bin/sh
# Bring up the built-in QCA6390 WLAN stack in recovery.
#
# The kernel is monolithic: the host driver is built in and is asked to load
# by writing ON to /dev/wlan. The chip's firmware, the daemons and the configs
# are on the vendor partition. The vendor is mounted at a private path, not at
# /vendor: the recovery's own /vendor holds the AERA supplicant and the
# crypto/GPU libraries, and the installers expect /vendor to be free.
#
# The kernel's firmware_class.path is the modem's image folder
# (/vendor/firmware_mnt/image), which is where the IPA firmware lives. That
# directory is overlaid with a tmpfs of symlinks to the real apnhlos image,
# plus a qca6390 symlink to the vendor's WLAN images, so both the IPA and the
# WLAN firmware load.
#
# Reference: Skyward r8q (devices/r8q.toml, crates/skyward/src/wlan.rs) and
# the bronco recovery's docs/wifi-support.md.

LOG=/tmp/wlan-start.log
: > "$LOG"

# TWRP's Fixup_Time resets the clock to the image's 2020 timestamp after init.
# Re-seed it once recovery is up so GnuTLS does not reject current TLS
# certificates as "not yet valid" (the RTC itself is not writable here).
# ro.build.date is a human-readable string that toybox date cannot parse, and
# TWRP zeroes ro.build.date.utc, so use the epoch it preserves in
# ro.build.date.utc_aera.
BUILD_EPOCH="$(getprop ro.build.date.utc_aera)"
[ -n "$BUILD_EPOCH" ] || BUILD_EPOCH="$(getprop ro.build.date.utc)"
case "$BUILD_EPOCH" in
    ''|0|*[!0-9]*) BUILD_EPOCH="" ;;
esac
if [ -n "$BUILD_EPOCH" ]; then
    date -u -s "@$BUILD_EPOCH" 2>>"$LOG" || true
else
    echo "wlan-start: no build epoch; clock not re-seeded" >> "$LOG"
fi
log() {
    echo "$(cut -d' ' -f1 /proc/uptime) wlan-start: $*" >> "$LOG"
    echo "wlan-start: $*" > /dev/kmsg 2>/dev/null
}
# Whole seconds since boot, from the same file log() timestamps with. The cnss
# gate uses it for a single monotonic deadline instead of a counter per step.
uptime_s() {
    up="$(cut -d' ' -f1 /proc/uptime)"
    echo "${up%%.*}"
}

# The heal of the real /data lives in its own script: it has to run whether or
# not the user ever enables recovery Wi-Fi, so it must not depend on this
# bring-up. It is called below, and its summary is logged with its result.
HEAL=/system/bin/heal-wlan-state.sh

# The overlay token: one random value per boot, kept in a property. The marker
# files below carry it, and properties do not survive a reboot, so a marker that
# an earlier boot left on the real userdata can never match this boot's token.
if [ -z "$(getprop aera.wlan.overlay_token)" ]; then
    OVERLAY_TOKEN="$( { cat /proc/sys/kernel/random/uuid 2>/dev/null || date +%s%N; } )"
    setprop aera.wlan.overlay_token "$OVERLAY_TOKEN"
else
    OVERLAY_TOKEN="$(getprop aera.wlan.overlay_token)"
fi
[ -n "$OVERLAY_TOKEN" ] ||
    log "no overlay token; no tmpfs marker can be proved this boot"

# A marker only counts when it holds this boot's token and the directory it sits
# in is a tmpfs. The content proves the overlay was written by this boot, the fs
# type proves the file is inside it and not on the real userdata.
marker_ok() {
    # $1 = marker file, $2 = the directory it sits in
    [ -n "$OVERLAY_TOKEN" ] || return 1
    [ -f "$1" ] || return 1
    [ "$(cat "$1" 2>/dev/null)" = "$OVERLAY_TOKEN" ] || return 1
    [ "$(stat -f -c %T "$2" 2>/dev/null)" = tmpfs ]
}

# True when the directory is provably a separate mount from its parent: a tmpfs
# stacked over the path has its own st_dev, and equal ids mean nothing is
# mounted there, so a marker written now would land on the real /data.
overlay_stacked() {
    # $1 = the overlay path, $2 = its parent directory.
    # Both ids have to exist: a path that is not there yet prints nothing, and an
    # empty value would compare unequal and claim a mount that was never stacked.
    # No "local": the recovery shell accepts it but does not keep the assignment.
    _child_dev="$(stat -c %d "$1" 2>/dev/null)"
    _parent_dev="$(stat -c %d "$2" 2>/dev/null)"
    [ -n "$_child_dev" ] && [ -n "$_parent_dev" ] && [ "$_child_dev" != "$_parent_dev" ]
}

# The recovery ramdisk itself reports tmpfs. Reuse a tmpfs only if it is
# mounted over the target directory, including when userdata is still locked.
ensure_tmpfs_overlay() {
    # $1 = the overlay path, $2 = its parent directory.
    if overlay_stacked "$1" "$2" && [ "$(stat -f -c %T "$1" 2>/dev/null)" = tmpfs ]; then
        return 0
    fi
    mount -t tmpfs tmpfs "$1" 2>>"$LOG"
}

# Remove a marker that does not hold this boot's token. On a tmpfs it is the
# leftover of a bootstrap that was killed, or of a /data that was mounted after
# the overlay; on the real userdata it is the marker an older build wrote there.
# Either way it is not ours, and it has to go before the checks below can be
# trusted. Only the exact filename, never the directory around it.
drop_stale_marker() {
    [ -f "$1" ] || return 0
    [ "$(cat "$1" 2>/dev/null)" = "$OVERLAY_TOKEN" ] && return 0
    if rm -f "$1" 2>>"$LOG"; then
        log "removed a stale marker at $1"
    else
        log "cannot remove the stale marker at $1"
    fi
}

# Heal the real /data, but only where it is really the real one: inside our own
# tmpfs the sockets belong to the daemons that are running right now, and
# removing them would break a live bring-up.
heal_real_data() {
    grep -q ' /data ' /proc/mounts || return 0
    if marker_ok /data/vendor/wifi/.aera-wifi-tmpfs /data/vendor/wifi; then
        log "the wifi overlay is this boot's; not healing through it"
        return 0
    fi
    # A marker that does not hold this boot's token is the old bug's file on the
    # real userdata, or the leftover of a killed bootstrap. Only the exact
    # filenames are removed; the directories around them are untouched.
    drop_stale_marker /data/vendor/wifi/.aera-wifi-tmpfs
    drop_stale_marker /data/vendor/conn/.aera-conn-tmpfs
    if overlay_stacked /data/vendor/wifi /data/vendor; then
        # A tmpfs is stacked over the directory but carries no token of ours: the
        # real /data is hidden, so there is nothing to heal from here.
        log "a tmpfs without this boot's token is over /data/vendor/wifi; not healing"
        return 0
    fi
    /system/bin/sh "$HEAL" 2>>"$LOG"
    log "heal-wlan-state.sh exited $?"
}

# The audio side needs no radio: the ADSP and its protection-domain services are
# started even when the WLAN bring-up was skipped.
start_audio_stack() {
    # Everything below writes under /vendor: it creates /vendor/dsp and mounts
    # the dsp partition there, and init runs pd-mapper and pm-service out of
    # /vendor/bin. That is only ever the recovery's own ramdisk. If an installer
    # left Android's real vendor partition mounted at /vendor, the mount and the
    # binaries would write into the phone's vendor partition, so refuse instead.
    case "$(stat -f -c %T /vendor 2>/dev/null)" in
        rootfs|tmpfs) ;;
        *)
            log "audio skipped: the ROM's vendor is in the way at /vendor"
            return 0
            ;;
    esac
    if grep -q ' /vendor ' /proc/mounts; then
        log "audio skipped: a vendor mount is in the way at /vendor"
        return 0
    fi
    # 13. The ADSP loads its AVS shared libraries (the audio_pd modules: decoders,
    #     fluence, ASM/ADM/AFE) from the dsp partition, which the phone's fstab
    #     mounts at /vendor/dsp. Recovery never mounts it, so the ADSP comes up
    #     without the ASM service and every PCM stream open fails with
    #     ADSP_EFAILED. Mount it before boot-adsp so the modules are present when
    #     the ADSP is brought out of reset.
    mkdir -p /vendor/dsp
    grep -q ' /vendor/dsp ' /proc/mounts ||
        mount -o ro,nosuid,nodev,barrier=1 /dev/block/bootdevice/by-name/dsp \
            /vendor/dsp 2>>"$LOG"
    log "dsp mounted: $(ls /vendor/dsp/adsp 2>/dev/null | wc -l) adsp modules"

    # 14. The audio PDR (avs/audio) is mapped by the Qualcomm protection-domain
    #     services. The phone's own init starts them from init.recovery.modem.rc,
    #     which recovery does not import. Start them after the WLAN bring-up so
    #     their QMI/QRTR use cannot race the cnss-daemon, then boot the ADSP once
    #     the PDR services are up.
    setprop ctl.start pd-mapper
    setprop ctl.start pm-service
    setprop ctl.start boot-adsp
    log "audio services started"
}

VENDOR=/tmp/wlan-vendor
APNHLOS=/tmp/apnhlos
LIBKT=/tmp/libkt
FW=/vendor/firmware_mnt

# The ROM's vendor must not be mounted at /vendor while this script runs. Every
# config below is written into the recovery's own /vendor, and the Qualcomm
# config and MAC files are also written there by the backend: on the real
# partition they would change Android's Wi-Fi identity. An installer can leave
# that mount behind, so release it before anything else runs.
if grep -q ' /vendor ' /proc/mounts; then
    log "releasing a /vendor mount left by an installer"
    umount /vendor 2>>"$LOG" || umount -l /vendor 2>>"$LOG"
    if grep -q ' /vendor ' /proc/mounts; then
        log "the /vendor mount is still there; skipping the WLAN bring-up"
        start_audio_stack
        exit 0
    fi
fi

# Already up: just make sure the supplicant is running. The heal still runs,
# because a build that planted its sockets in the real /data leaves damage that
# only a run with /data mounted can clear.
if [ -e /sys/class/net/wlan0 ]; then
    log "wlan0 already present"
    heal_real_data
    ifconfig wlan0 up 2>>"$LOG"
    setprop ctl.start wpa_supplicant
    # The audio side does not depend on the radio, and this shortcut returns
    # before the WLAN bring-up reaches its own call.
    start_audio_stack
    exit 0
fi

# 1. Mount the real vendor read-only at a private path.
mkdir -p "$VENDOR"
if ! grep -q " $VENDOR " /proc/mounts; then
    for dev in /dev/block/mapper/vendor /dev/block/bootdevice/by-name/vendor /dev/block/dm-1; do
        [ -e "$dev" ] || continue
        mount -o ro "$dev" "$VENDOR" 2>>"$LOG" && break
    done
fi
if ! grep -q " $VENDOR " /proc/mounts; then
    log "cannot mount the vendor partition"
    # Bailing out of the WLAN bring-up must not cost the audio stack.
    start_audio_stack
    exit 1
fi
log "vendor mounted"
# The mount is back: a later install must run release-mounts again instead of
# trusting a stale "released" property from an earlier install.
setprop aera.mounts.released 0

# 2. The kernel's firmware path is the modem's image folder. Mount apnhlos
#    privately and overlay that folder with a tmpfs of symlinks: the IPA
#    firmware comes from apnhlos, the WLAN images from the vendor.
mkdir -p "$APNHLOS"
if ! grep -q " $APNHLOS " /proc/mounts; then
    mount -o ro /dev/block/bootdevice/by-name/apnhlos "$APNHLOS" 2>>"$LOG"
fi
log "apnhlos mounted"
umount "$FW" 2>/dev/null
log "fw unmounted"
mkdir -p "$FW"
mount -t tmpfs tmpfs "$FW" 2>>"$LOG"
log "tmpfs mounted"
mkdir -p "$FW/image"
for f in "$APNHLOS"/image/*; do
    [ -e "$f" ] && ln -sfn "$f" "$FW/image/"
done
ln -sfn "$VENDOR/firmware/qca6390" "$FW/image/qca6390"
# The CS35L41 speaker/earpiece amps load their protection DSP firmware and
# calibration from the vendor's firmware folder. The driver's
# firmware_class.path points at this image folder, so link the files here.
for f in "$VENDOR"/firmware/cs35l40-*; do
    [ -e "$f" ] && ln -sfn "$f" "$FW/image/${f##*/}"
done
# pd-mapper runs as the system uid and reads the protection-domain JSON from
# this folder. The apnhlos vfat is mounted root-only (fmask=0077), so the
# symlinked .jsn files are unreadable to it and it parses zero configs; the
# audio PDR (avs/audio) is then never published to the service locator and the
# ADSP rejects every stream open. Copy the JSON as plain files and make the
# folder traversable so pd-mapper can read it.
chmod 0755 "$FW/image"
for f in "$APNHLOS"/image/*.jsn; do
    [ -e "$f" ] || continue
    rm -f "$FW/image/${f##*/}"
    cp "$f" "$FW/image/${f##*/}"
    chmod 0644 "$FW/image/${f##*/}"
done
log "symlinks done"
log "pd-mapper json: $(ls "$FW/image"/*.jsn 2>/dev/null | wc -l) files"
log "firmware: apnhlos=$(grep -c " $APNHLOS " /proc/mounts) qca6390=$(readlink "$FW/image/qca6390")"

# 3. efs and persist: macloader reads the factory MAC from efs, and the
#    phone's programs still open /persist.
mkdir -p /mnt/vendor/efs /mnt/vendor/persist
grep -q ' /mnt/vendor/efs ' /proc/mounts ||
    mount -o ro /dev/block/bootdevice/by-name/efs /mnt/vendor/efs 2>>"$LOG"
grep -q ' /mnt/vendor/persist ' /proc/mounts ||
    mount -o ro /dev/block/bootdevice/by-name/persist /mnt/vendor/persist 2>>"$LOG"
ln -sfn /mnt/vendor/efs /efs
ln -sfn /mnt/vendor/persist /persist
log "efs/persist mounted"

# 4. The configs the host driver and the supplicant read. Keep them in the
#    recovery's own /vendor, which is writable and never unmounted. The ROM's
#    vendor must not be mounted at /vendor here: writing the supplicant configs
#    and the MAC file into the real vendor partition would change Android's
#    Wi-Fi identity, so a leftover mount from an installer is released first.
mkdir -p /vendor/etc/wifi /etc/firmware/wlan /tmp/recovery
cp -f "$VENDOR/etc/wifi/WCNSS_qcom_cfg.ini" /vendor/etc/wifi/ 2>>"$LOG"
cp -f "$VENDOR/etc/wifi/WCNSS_qcom_cfg.ini" /etc/firmware/wlan/ 2>>"$LOG"
# The AERA supplicant drops to the wifi uid, so it must be able to walk to
# the config and read it. The vendor config carries options this build does
# not use; a minimal one with sae_pwe=2 (WPA3/SAE, as the stock config has)
# is what the recovery needs.
chmod 0755 /vendor/etc /vendor/etc/wifi
cat > /vendor/etc/wifi/wpa_supplicant.conf <<EOF
ctrl_interface=/tmp/recovery/sockets
update_config=1
sae_pwe=2
pmf=1
EOF
cp -f /vendor/etc/wifi/wpa_supplicant.conf /tmp/recovery/ 2>>"$LOG"
chmod 0644 /vendor/etc/wifi/WCNSS_qcom_cfg.ini /vendor/etc/wifi/wpa_supplicant.conf

# The host driver asks the firmware loader for wlan/qca_cld/WCNSS_qcom_cfg.ini
# (not wlan/WCNSS_qcom_cfg.ini). Put it where the loader looks.
mkdir -p "$FW/image/wlan/qca_cld" /vendor/firmware/wlan/qca_cld
cp -f /vendor/etc/wifi/WCNSS_qcom_cfg.ini /vendor/firmware/wlan/qca_cld/ 2>>"$LOG"
ln -sfn /vendor/etc/wifi/WCNSS_qcom_cfg.ini "$FW/image/wlan/qca_cld/WCNSS_qcom_cfg.ini"
[ -e /vendor/firmware/wlan/qca_cld/wlan_mac.bin ] &&
    ln -sfn /vendor/firmware/wlan/qca_cld/wlan_mac.bin "$FW/image/wlan/qca_cld/wlan_mac.bin"
# -C is only used when -c is absent; the control interface belongs in the
# config file.
grep -q '^ctrl_interface=' /tmp/recovery/wpa_supplicant.conf ||
    echo 'ctrl_interface=/tmp/recovery/sockets' >> /tmp/recovery/wpa_supplicant.conf
log "configs written"

# The AERA backend fires the bring-up by setting sys.aera.wlan.up=1 and then
# waits only 20 s for init.svc.wpa_supplicant to reach "running". Everything
# from here on (firmware symlinks, cnss-daemon, /dev/wlan, the interface) is
# slower than that, so start the wrapper now that its config and control
# directory exist: it keeps the service "running" and execs the real
# supplicant once wlan0 appears.
mkdir -p /tmp/recovery/sockets
chmod 0755 /tmp/recovery
chown wifi:wifi /tmp/recovery/sockets
chmod 0777 /tmp/recovery/sockets
setprop ctl.start wpa_supplicant
log "supplicant wrapper started"

# 5. The vendor's libc++ is the one the vendor's programs were built against.
mkdir -p "$LIBKT"
cp -f "$VENDOR/lib64/libc++.so" "$LIBKT/libc++.so" 2>>"$LOG"
chmod 755 "$LIBKT"
chmod 644 "$LIBKT/libc++.so"
log "libkt ready"

# 6. The IPA node: the phone's own init writes it at early-boot, and the WLAN
#    host driver refuses to probe if the IPA's SMMU view is not set.
[ -e /dev/ipa ] && echo 1 > /dev/ipa 2>>"$LOG"
log "ipa ready"

# 7. cnss-daemon needs its socket directory before it can bind
#    cnss_user_server, but it must never touch real /data: files created here
#    carry recovery's SELinux label, and Android's cnss-daemon is then denied
#    unlinking the stale socket ("Address already in use"), which leaves Wi-Fi,
#    hotspot and networking dead in Android until /data is wiped. Put a tmpfs
#    over the directory so the sockets vanish with this boot.
#
#    A locked userdata must not take the radio down with it either: recovery
#    still needs Wi-Fi while /data is absent (updater, installer downloads) and
#    after a wipe, so when /data is not mounted the same tmpfs goes over a
#    ramdisk-backed directory.
#
#    Everything below is gated on data_isolated: without the overlay proved to
#    be ours (this boot's token in the marker, a tmpfs at the path, and a st_dev
#    of its own), the daemons are not started at all, because a single socket in
#    the real /data is what breaks Android's Wi-Fi until the phone is wiped.
data_isolated=0
if grep -q ' /data ' /proc/mounts; then
    # Heal the real /data before the tmpfs hides it.
    heal_real_data
else
    log "data is not mounted; using a ramdisk-backed wifi directory"
    # cnss-daemon and macloader need to traverse the ramdisk's /data/vendor,
    # which can be root-only. Keep the directory open as the working directory
    # so a concurrent userdata mount cannot redirect chmod to Android's data.
    if ! (
        mkdir -p /data/vendor &&
        cd /data/vendor &&
        ramdisk_dev="$(stat -c %d /)" &&
        [ -n "$ramdisk_dev" ] &&
        [ "$(stat -c %d .)" = "$ramdisk_dev" ] &&
        chmod 0711 .
    ) 2>>"$LOG"; then
        log "cannot set traversal permissions on ramdisk /data/vendor"
    fi
fi
mkdir -p /data/vendor/wifi
# The marker proves the overlay is the one this boot mounted: it holds the boot's
# overlay token and lives inside the tmpfs, so a /data mounted later hides it and
# the check fails. It is written last, never before the mount is known to have
# taken, and never unless the path is provably a separate mount from /data/vendor:
# a marker created into the real /data would poison the partition and then pass
# its own test on every later boot.
wifi_marker=/data/vendor/wifi/.aera-wifi-tmpfs
if ! marker_ok "$wifi_marker" /data/vendor/wifi; then
    # A marker that is not this boot's is not evidence of anything: drop it and
    # start over, so a poisoned or half-written file cannot be trusted.
    drop_stale_marker "$wifi_marker"
    # A tmpfs with no marker of ours means the bootstrap was killed between the
    # mount and the marker write, or that /data was decrypted after the daemons
    # had already bound their sockets in it; they keep the old inodes, so restart
    # them onto the fresh one.
    if grep -q ' /data/vendor/wifi tmpfs ' /proc/mounts; then
        log "wifi tmpfs carries no marker of this boot; restarting the WLAN daemons"
        for svc in wpa_supplicant cnss-daemon macloader qrtr-ns; do
            setprop ctl.stop "$svc"
        done
        sleep 0.3
    fi
    if ensure_tmpfs_overlay /data/vendor/wifi /data/vendor; then
        # Write the marker only when a tmpfs is really stacked here: the same
        # st_dev as /data/vendor means the directory is still the real userdata.
        if ! overlay_stacked /data/vendor/wifi /data/vendor; then
            log "no tmpfs was mounted over /data/vendor/wifi"
        elif printf '%s\n' "$OVERLAY_TOKEN" > "$wifi_marker" 2>>"$LOG"; then
            # Re-verify what was just written. A marker that does not verify is
            # removed again, so a later run retries instead of trusting it.
            if marker_ok "$wifi_marker" /data/vendor/wifi &&
               overlay_stacked /data/vendor/wifi /data/vendor; then
                log "wifi overlay marker written"
            else
                rm -f "$wifi_marker" 2>>"$LOG"
                log "the wifi marker did not verify; removed it"
            fi
        else
            log "cannot write the wifi marker"
        fi
    else
        log "cannot mount a tmpfs over /data/vendor/wifi"
    fi
fi
if marker_ok "$wifi_marker" /data/vendor/wifi &&
   overlay_stacked /data/vendor/wifi /data/vendor; then
    data_isolated=1
    mkdir -p /data/vendor/wifi/sockets /data/vendor/wifi/wpa/sockets
    chown -R system:system /data/vendor/wifi
    chmod 0770 /data/vendor/wifi/sockets
    chmod 0777 /data/vendor/wifi/wpa/sockets
    log "wifi dirs ready"
else
    log "cannot isolate /data/vendor/wifi behind a tmpfs; not using the radio"
fi

# The MAC node belongs to wifi, as the phone's own init gives it; macloader runs
# as that user and cannot write a root-owned node.
[ -e /sys/wifi/mac_addr ] && chown wifi:wifi /sys/wifi/mac_addr &&
    chmod 0660 /sys/wifi/mac_addr

# macloader keeps its notes in /data/vendor/conn as the wifi user (the Skyward
# r8q bring-up creates it the same way). It sits outside the wifi directory, so
# it gets its own overlay and its own sentinel. Without it macloader still
# writes /sys/wifi/mac_addr, so a failure here is not fatal.
conn_isolated=0
if [ "$data_isolated" = 1 ]; then
    mkdir -p /data/vendor/conn
    conn_marker=/data/vendor/conn/.aera-conn-tmpfs
    if ! marker_ok "$conn_marker" /data/vendor/conn; then
        # Same rule as the wifi overlay: a marker without this boot's token is
        # not ours, and the marker is written only over a provably separate
        # mount, then re-verified and removed if that check fails.
        drop_stale_marker "$conn_marker"
        if ensure_tmpfs_overlay /data/vendor/conn /data/vendor; then
            if ! overlay_stacked /data/vendor/conn /data/vendor; then
                log "no tmpfs was mounted over /data/vendor/conn"
            elif printf '%s\n' "$OVERLAY_TOKEN" > "$conn_marker" 2>>"$LOG"; then
                if marker_ok "$conn_marker" /data/vendor/conn &&
                   overlay_stacked /data/vendor/conn /data/vendor; then
                    log "conn overlay marker written"
                else
                    rm -f "$conn_marker" 2>>"$LOG"
                    log "the conn marker did not verify; removed it"
                fi
            else
                log "cannot write the conn marker"
            fi
        else
            log "cannot mount a tmpfs over /data/vendor/conn"
        fi
    fi
    if marker_ok "$conn_marker" /data/vendor/conn &&
       overlay_stacked /data/vendor/conn /data/vendor; then
        conn_isolated=1
        chown wifi:wifi /data/vendor/conn
        chmod 0771 /data/vendor/conn
        log "conn dir ready"
    else
        log "cannot isolate /data/vendor/conn; leaving it alone"
    fi
fi

# 8. The name service and the chip's board-data daemon. cnss-daemon looks the
#    firmware's service up on the QRTR bus, so give the name service a moment
#    before starting it.
#
#    The whole gate runs against one deadline: every step used to restart its own
#    counter, so a slow qrtr-ns silently ate into the daemon's window and the
#    total budget was never written down.
daemon_ready=0
cnss_pid=""
if [ "$data_isolated" = 1 ]; then
    gate_start="$(uptime_s)"
    gate_deadline=$((gate_start + 20))
    log "cnss gate open for 20s (deadline ${gate_deadline}s uptime)"
    # A cnss_user_server left by an earlier instance has no listener behind it,
    # and it makes the check below pass before the daemon this boot starts has
    # bound anything: fs_ready and the driver load then run without a listener
    # and the radio is stranded for the boot. Stop the service, wait for it to
    # go, then remove the socket. It sits inside our tmpfs overlay, so removing
    # it cannot touch the real /data.
    setprop ctl.stop cnss-daemon
    i=0
    while [ "$(getprop init.svc.cnss-daemon)" = "running" ] && [ "$i" -lt 30 ]; do
        sleep 0.1
        i=$((i + 1))
    done
    if [ -e /data/vendor/wifi/sockets/cnss_user_server ]; then
        rm -f /data/vendor/wifi/sockets/cnss_user_server 2>>"$LOG" &&
            log "removed the stale cnss_user_server before starting the daemon"
    fi
    setprop ctl.start qrtr-ns
    while [ "$(getprop init.svc.qrtr-ns)" != "running" ] &&
          [ "$(uptime_s)" -lt "$gate_deadline" ]; do
        sleep 0.1
    done
    setprop ctl.start cnss-daemon
    while [ "$(uptime_s)" -lt "$gate_deadline" ]; do
        if [ -S /data/vendor/wifi/sockets/cnss_user_server ]; then
            # The socket only counts with a pid behind it: init reports a freshly
            # forked service as running before the daemon has bound anything.
            cnss_pid="$(getprop init.svc_debug_pid.cnss-daemon)"
            if [ -n "$cnss_pid" ] &&
               [ "$(getprop init.svc.cnss-daemon)" = "running" ]; then
                daemon_ready=1
                break
            fi
        fi
        sleep 0.1
    done
    if [ "$daemon_ready" = 1 ]; then
        log "cnss-daemon ready (pid $cnss_pid) after $(( $(uptime_s) - gate_start ))s"
    else
        # Do not go on: fs_ready starts the chip's cold-boot calibration and the
        # driver load happens once per boot, so a load attempted without the
        # daemon stalls cnss2 for 20 s and leaves the radio unusable until
        # reboot.
        log "cnss-daemon did not open cnss_user_server within 20s; not loading the driver"
        # Leave the supplicant wrapper stopped: the backend only re-triggers this
        # script when the service is not running, so a wrapper left running would
        # make the next enable wait instead of retrying the bring-up. The name
        # service goes with it: kept up for a daemon that never bound, it only
        # leaves the next attempt starting from a half-live stack.
        setprop ctl.stop wpa_supplicant
        setprop ctl.stop qrtr-ns
        log "cnss gate failed; recovery needs a reboot before the next attempt"
    fi
else
    log "skipping the WLAN daemons: /data/vendor/wifi is not isolated"
fi

# The gate above can be a second or two old by now, so look once more, right
# before the write that starts calibration: the daemon must still be running,
# still own the socket, and still have a pid.
cnss_lost=0
if [ ! -e /data/vendor/wifi/sockets/cnss_user_server ]; then
    cnss_lost=1
elif [ -z "$cnss_pid" ]; then
    cnss_lost=1
elif [ "$(getprop init.svc.cnss-daemon)" != "running" ]; then
    cnss_lost=1
fi
if [ "$daemon_ready" = 1 ] && [ "$cnss_lost" = 1 ]; then
    daemon_ready=0
    log "cnss-daemon went away before fs_ready; not loading the driver"
    setprop ctl.stop wpa_supplicant
    setprop ctl.stop qrtr-ns
    log "cnss gate failed; recovery needs a reboot before the next attempt"
fi

skip_wlan0_wait=0
if [ "$daemon_ready" = 1 ]; then
    # 9. Tell the kernel the filesystem is ready: this starts cold-boot
    #    calibration, which the driver load below waits for. The write is checked:
    #    a refused write used to pass silently, and the log then showed a load
    #    with no calibration behind it and nothing to say why.
    fs_ready_ok=0
    if echo 1 > /sys/kernel/cnss/fs_ready 2>>"$LOG"; then
        fs_ready_ok=1
        log "fs_ready written"
    else
        log "cannot write fs_ready; cold-boot calibration has not started"
    fi

    # 10. The MAC loader.
    [ "$conn_isolated" = 1 ] && setprop ctl.start macloader

    # 11. Ask the resident host driver to load. The write does not return until
    #     the chip's firmware has booted, so it runs in the background, and its
    #     pid is kept so the wait below can report what became of it.
    #
    #     Without fs_ready the chip never runs cold-boot calibration, the load
    #     fails, and because the driver loads once per boot that failure consumes
    #     the only attempt the recovery gets. Skip the load instead and say so.
    load_pid=""
    if [ "$fs_ready_ok" != 1 ]; then
        # Nothing was loaded, so no interface is coming and the 90 s wait below
        # would only delay the audio stack. Stop the wrapper so the backend's next
        # enable retries the bring-up instead of finding the service "running".
        log "not loading the driver: the calibration handshake did not happen;"
        log "Wi-Fi can be enabled again without rebooting the recovery"
        setprop ctl.stop wpa_supplicant
        skip_wlan0_wait=1
    elif [ -e /dev/wlan ]; then
        ( echo ON > /dev/wlan ) >/dev/null 2>&1 &
        load_pid=$!
        log "driver load requested in pid $load_pid"
    else
        log "no /dev/wlan node; the driver cannot be asked to load"
    fi

    # 12. Wait for the interface. cnss2 gives up on the firmware after 20 s, but
    #     a cold boot can need longer, and the supplicant wrapper waits 90 s of
    #     its own, so wait the same here. A slow load must not skip the audio and
    #     ADSP steps below: the recovery needs those even without a radio.
    i=0
    while [ "$skip_wlan0_wait" = 0 ] && [ ! -e /sys/class/net/wlan0 ] && [ "$i" -lt 900 ]; do
        sleep 0.1
        i=$((i + 1))
    done

    # A child that is still alive after the wait means the firmware boot has not
    # returned yet; otherwise report how the write ended.
    if [ -n "$load_pid" ]; then
        if kill -0 "$load_pid" 2>/dev/null; then
            log "driver load child $load_pid is still running"
        else
            wait "$load_pid" 2>/dev/null
            load_status=$?
            log "driver load child $load_pid exited with status $load_status"
        fi
    fi

    if [ ! -e /sys/class/net/wlan0 ]; then
        log "wlan0 did not appear; continuing without the radio"
    else
        log "wlan0 appeared after $((i * 100))ms"
        ifconfig wlan0 up 2>>"$LOG"
        log "wlan0 up, mac=$(cat /sys/class/net/wlan0/address 2>/dev/null)"
    fi
fi

start_audio_stack

log "done"
