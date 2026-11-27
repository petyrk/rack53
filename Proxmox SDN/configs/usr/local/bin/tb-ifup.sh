#!/bin/bash
# Bring up a Thunderbolt interface once the kernel has created it
IFACE="$1"
LOG="/var/log/tb-ifup.log"

for attempt in $(seq 1 10); do
    if ip link show "$IFACE" >/dev/null 2>&1; then
        echo "$(date -Is) ifup $IFACE (attempt $attempt)" >> "$LOG"
        if /usr/sbin/ifup "$IFACE" >> "$LOG" 2>&1; then
            exit 0
        fi
    fi
    sleep 3
done

echo "$(date -Is) ifup $IFACE FAILED after 10 attempts" >> "$LOG"
exit 1
