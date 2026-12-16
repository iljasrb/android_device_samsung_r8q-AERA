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

# The audio side needs no radio: the ADSP and its protection-domain services are
# started even when the WLAN bring-up was skipped.
start_audio_stack() {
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
    # Only when no overlay of ours exists: inside our own tmpfs those sockets
    # belong to the daemons that are running right now.
    if grep -q ' /data ' /proc/mounts &&
       [ ! -f /data/vendor/wifi/.aera-wifi-tmpfs ]; then
        rm -rf /data/vendor/wifi/sockets /data/vendor/wifi/wpa 2>/dev/null
        log "stale wifi sockets removed from the mounted /data"
    fi
    ifconfig wlan0 up 2>>"$LOG"
    setprop ctl.start wpa_supplicant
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
#    be ours, the daemons are not started at all, because a single socket in the
#    real /data is what breaks Android's Wi-Fi until the phone is wiped.
data_isolated=0
if grep -q ' /data ' /proc/mounts &&
   [ ! -f /data/vendor/wifi/.aera-wifi-tmpfs ]; then
    # Heal entries left behind by older builds, which the old recursive chown
    # left owned by the wrong user with recovery's label. Only the socket
    # directories: they are runtime state that Android recreates. hostapd's
    # directory holds Android's hotspot configuration and is left untouched (the
    # overlay hides it for this session anyway).
    rm -rf /data/vendor/wifi/sockets /data/vendor/wifi/wpa 2>/dev/null
    log "data mounted; stale wifi sockets removed"
else
    log "data is not mounted; using a ramdisk-backed wifi directory"
fi
mkdir -p /data/vendor/wifi
# The marker proves the overlay is the one this script mounted: it lives inside
# the tmpfs, so a /data mounted later hides it and the check fails. It is written
# last, never before the mount is known to have taken: a marker created into the
# real /data would poison the partition and pass its own test.
wifi_marker=/data/vendor/wifi/.aera-wifi-tmpfs
if [ ! -f "$wifi_marker" ]; then
    # A tmpfs of ours that is no longer visible means /data was decrypted after
    # the daemons had already bound their sockets in it; they keep the old
    # inodes, so restart them onto the fresh one.
    if grep -q ' /data/vendor/wifi tmpfs ' /proc/mounts; then
        log "wifi tmpfs was hidden by a later /data mount; restarting the WLAN daemons"
        for svc in wpa_supplicant cnss-daemon macloader qrtr-ns; do
            setprop ctl.stop "$svc"
        done
        sleep 0.3
    fi
    wifi_dev_before="$(stat -c %d /data/vendor/wifi 2>/dev/null)"
    if [ "$(stat -f -c %T /data/vendor/wifi 2>/dev/null)" = tmpfs ] ||
       mount -t tmpfs tmpfs /data/vendor/wifi 2>>"$LOG"; then
        # Only write the marker when the mounted filesystem really changed, so an
        # unrelated filesystem at this path cannot be mistaken for our overlay.
        if [ -n "$wifi_dev_before" ] &&
           [ "$wifi_dev_before" = "$(stat -c %d /data/vendor/wifi 2>/dev/null)" ]; then
            log "no tmpfs was mounted over /data/vendor/wifi"
        elif ! : > "$wifi_marker" 2>>"$LOG"; then
            log "cannot write the wifi marker"
        fi
    else
        log "cannot mount a tmpfs over /data/vendor/wifi"
    fi
fi
if [ -f "$wifi_marker" ] &&
   [ "$(stat -f -c %T /data/vendor/wifi 2>/dev/null)" = tmpfs ]; then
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
    if [ ! -f "$conn_marker" ]; then
        conn_dev_before="$(stat -c %d /data/vendor/conn 2>/dev/null)"
        if [ "$(stat -f -c %T /data/vendor/conn 2>/dev/null)" = tmpfs ] ||
           mount -t tmpfs tmpfs /data/vendor/conn 2>>"$LOG"; then
            if [ -n "$conn_dev_before" ] &&
               [ "$conn_dev_before" = "$(stat -c %d /data/vendor/conn 2>/dev/null)" ]; then
                log "no tmpfs was mounted over /data/vendor/conn"
            elif ! : > "$conn_marker" 2>>"$LOG"; then
                log "cannot write the conn marker"
            fi
        else
            log "cannot mount a tmpfs over /data/vendor/conn"
        fi
    fi
    if [ -f "$conn_marker" ] &&
       [ "$(stat -f -c %T /data/vendor/conn 2>/dev/null)" = tmpfs ]; then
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
daemon_ready=0
if [ "$data_isolated" = 1 ]; then
    setprop ctl.start qrtr-ns
    i=0
    while [ "$(getprop init.svc.qrtr-ns)" != "running" ] && [ "$i" -lt 30 ]; do
        sleep 0.1
        i=$((i + 1))
    done
    setprop ctl.start cnss-daemon
    i=0
    while [ "$i" -lt 200 ]; do
        if [ -S /data/vendor/wifi/sockets/cnss_user_server ] &&
           [ "$(getprop init.svc.cnss-daemon)" = "running" ]; then
            daemon_ready=1
            break
        fi
        sleep 0.1
        i=$((i + 1))
    done
    if [ "$daemon_ready" = 1 ]; then
        log "cnss-daemon ready after $((i * 100))ms"
    else
        # Do not go on: fs_ready starts the chip's cold-boot calibration and the
        # driver load happens once per boot, so a load attempted without the
        # daemon stalls cnss2 for 20 s and leaves the radio unusable until
        # reboot.
        log "cnss-daemon did not open cnss_user_server; not loading the driver"
        # Leave the supplicant wrapper stopped: the backend only re-triggers this
        # script when the service is not running, so a wrapper left running would
        # make the next enable wait instead of retrying the bring-up.
        setprop ctl.stop wpa_supplicant
    fi
else
    log "skipping the WLAN daemons: /data/vendor/wifi is not isolated"
fi

if [ "$daemon_ready" = 1 ]; then
    # 9. Tell the kernel the filesystem is ready: this starts cold-boot
    #    calibration, which the driver load below waits for.
    echo 1 > /sys/kernel/cnss/fs_ready 2>>"$LOG"
    log "fs_ready written"

    # 10. The MAC loader.
    [ "$conn_isolated" = 1 ] && setprop ctl.start macloader

    # 11. Ask the resident host driver to load. The write does not return until
    #     the chip's firmware has booted, so it runs in the background.
    if [ -e /dev/wlan ]; then
        ( echo ON > /dev/wlan ) >/dev/null 2>&1 &
    fi
    log "driver load requested"

    # 12. Wait for the interface. cnss2 gives up on the firmware after 20 s, but
    #     a cold boot can need longer, and the supplicant wrapper waits 90 s of
    #     its own, so wait the same here. A slow load must not skip the audio and
    #     ADSP steps below: the recovery needs those even without a radio.
    i=0
    while [ ! -e /sys/class/net/wlan0 ] && [ "$i" -lt 900 ]; do
        sleep 0.1
        i=$((i + 1))
    done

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
