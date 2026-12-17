#!/system/bin/sh
# Boot the audio DSP. The phone's own init boots it; recovery's init does not,
# so the ASoC machine driver never registers a card and /proc/asound/cards
# stays empty. The write blocks until the firmware has loaded.
#
# Both failures used to pass for success: a missing node was skipped silently and
# a refused write went nowhere, so the recovery logged an audio stack that never
# started. Say which one happened.
NODE=/sys/kernel/boot_adsp/boot
if [ ! -e "$NODE" ]; then
    echo "boot-adsp: no $NODE; the ADSP cannot be brought out of reset" > /dev/kmsg 2>/dev/null
    exit 1
fi
if ! _error=$(echo 1 2>&1 > "$NODE"); then
    echo "boot-adsp: the ADSP refused the boot request: $_error" > /dev/kmsg 2>/dev/null
    exit 1
fi
echo "boot-adsp: ADSP boot requested" > /dev/kmsg 2>/dev/null
exit 0
