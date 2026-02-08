#!/bin/bash
set -e

IMGFILE="/var/lib/vz/lvmthin.img"
VGNAME="pve-thin"
THINPOOL="data"

get_loop_dev() {
    losetup -j "$IMGFILE" 2>/dev/null | awk -F: '{print $1}' | head -1
}

case "$1" in
    start)
        # Check if already set up
        EXISTING=$(get_loop_dev)
        if [ -n "$EXISTING" ]; then
            echo "Loop device already active: $EXISTING"
        else
            # Use losetup -f to auto-assign a free loop device
            LOOPDEV=$(losetup -f --show "$IMGFILE")
            echo "Attached $IMGFILE to $LOOPDEV"
        fi

        # Get the actual loop device (whether existing or newly created)
        LOOPDEV=$(get_loop_dev)
        LOOPNAME=$(basename "$LOOPDEV")

        # Wait briefly for device to settle
        sleep 1

        # Optimize I/O: increase read-ahead for better sequential read performance
        if [ -f "/sys/block/$LOOPNAME/queue/read_ahead_kb" ]; then
            echo 256 > "/sys/block/$LOOPNAME/queue/read_ahead_kb"
        fi

        # Scan for PV and activate VG
        pvscan --cache 2>/dev/null || true
        vgchange -ay "$VGNAME" 2>/dev/null || true

        # Verify thin pool is active
        if lvs "$VGNAME/$THINPOOL" &>/dev/null; then
            echo "Thin pool $VGNAME/$THINPOOL is active"
        else
            echo "ERROR: Thin pool $VGNAME/$THINPOOL not found!" >&2
            exit 1
        fi
        ;;

    stop)
        # Deactivate VG first
        vgchange -an "$VGNAME" 2>/dev/null || true

        # Detach loop device
        LOOPDEV=$(get_loop_dev)
        if [ -n "$LOOPDEV" ]; then
            losetup -d "$LOOPDEV" 2>/dev/null || true
            echo "Detached $LOOPDEV"
        fi
        ;;

    status)
        LOOPDEV=$(get_loop_dev)
        if [ -n "$LOOPDEV" ]; then
            echo "Loop device: $LOOPDEV -> $IMGFILE"
            lvs "$VGNAME/$THINPOOL" 2>/dev/null || echo "Thin pool not active"
        else
            echo "Not active"
            exit 1
        fi
        ;;

    *)
        echo "Usage: $0 {start|stop|status}" >&2
        exit 1
        ;;
esac
