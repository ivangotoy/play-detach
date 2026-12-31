#!/system/bin/sh
rm -rf /data/adb/play-detach
# Not found before the first unlock: then the command takes itself away at
# its next use (see customize.sh)
TERMUX_CMD=/data/data/com.termux/files/usr/bin/play-detach
grep -q '/data/adb/modules/play-detach/' "$TERMUX_CMD" 2>/dev/null && rm -f "$TERMUX_CMD"
