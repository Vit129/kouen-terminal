#!/bin/sh
# Manual CLI helper for installing, uninstalling, or checking `KouenSleepHelper`
# (the single-authority root LaunchDaemon that manages `pmset -a disablesleep 0|1`
# via PID-bound monotonic leases).
# Normally zero-terminal UI handles this via `SMAppService.daemon` or the GUI admin prompt.
#   sudo Scripts/closed-lid-helper.sh install | uninstall | status
set -eu

DEST_BIN=/Library/PrivilegedHelperTools/com.vit129.kouen.sleep-helper
DEST_PLIST=/Library/LaunchDaemons/com.vit129.kouen.sleep-helper.plist
LABEL=com.vit129.kouen.sleep-helper
SOCK=/var/run/kouen-sleep-helper.sock
LEGACY_HELPER=/Library/PrivilegedHelperTools/kouen-pmset
LEGACY_SUDOERS=/etc/sudoers.d/kouen-pmset

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"

die() { echo "error: $*" >&2; exit 1; }

find_helper_bin() {
    for candidate in \
        "/Applications/Kouen.app/Contents/MacOS/KouenSleepHelper" \
        "$ROOT_DIR/.build/release/KouenSleepHelper" \
        "$ROOT_DIR/.build/debug/KouenSleepHelper"; do
        if [ -f "$candidate" ] && [ ! -L "$candidate" ]; then
            echo "$candidate"
            return 0
        fi
    done
    return 1
}

case "${1:-}" in
install)
    [ "$(id -u)" -eq 0 ] || die "run with sudo"
    src_bin="$(find_helper_bin)" || die "KouenSleepHelper binary not found (build release first or install /Applications/Kouen.app)"
    mkdir -p /Library/PrivilegedHelperTools /Library/LaunchDaemons
    install -o root -g wheel -m 755 "$src_bin" "$DEST_BIN"
    cat > "$DEST_PLIST" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>$DEST_BIN</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<key>StandardErrorPath</key>
	<string>/var/log/kouen-sleep-helper.err</string>
</dict>
</plist>
PLIST_EOF
    chmod 644 "$DEST_PLIST"
    chown root:wheel "$DEST_PLIST"
    rm -f "$LEGACY_HELPER" "$LEGACY_SUDOERS"
    /bin/launchctl bootout "system/$LABEL" >/dev/null 2>&1 || true
    /bin/launchctl bootstrap system "$DEST_PLIST"
    /bin/launchctl kickstart -k "system/$LABEL" >/dev/null 2>&1 || true
    echo "installed $DEST_BIN and $DEST_PLIST"
    ;;
uninstall)
    [ "$(id -u)" -eq 0 ] || die "run with sudo"
    /usr/bin/pmset -a disablesleep 0 >/dev/null 2>&1 || true
    /bin/launchctl bootout "system/$LABEL" >/dev/null 2>&1 || true
    rm -f "$DEST_PLIST" "$DEST_BIN" "$LEGACY_HELPER" "$LEGACY_SUDOERS" "$SOCK"
    echo "removed KouenSleepHelper and legacy artifacts; normal sleep restored"
    ;;
status)
    [ -S "$SOCK" ] && echo "socket: active ($SOCK)" || echo "socket: not listening ($SOCK)"
    [ -x "$DEST_BIN" ] && echo "fallback binary: installed ($DEST_BIN)" || echo "fallback binary: not installed"
    ([ -e "$LEGACY_HELPER" ] || [ -e "$LEGACY_SUDOERS" ]) && echo "legacy kouen-pmset: present" || echo "legacy kouen-pmset: absent"
    /usr/bin/pmset -g | grep -i SleepDisabled || echo "SleepDisabled: 0"
    ;;
*)
    echo "usage: sudo $0 install|uninstall|status" >&2; exit 64 ;;
esac
