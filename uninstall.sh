#!/bin/bash
set -euo pipefail

if [[ $(uname -s) != Darwin || $(id -u) == 0 || $# != 0 ]]; then
    echo 'Usage (run as your logged-in macOS user): bash uninstall.sh' >&2
    exit 1
fi

label=io.github.ollie2a.mac-bt-label-bridge
base="$HOME/Library/Application Support/$label"
plist="$HOME/Library/LaunchAgents/$label.plist"
domain="gui/$(id -u)"

if [[ ! -e $base && ! -L $base && ! -e $plist && ! -L $plist ]]; then
    echo 'No managed installation found.'
    exit 0
fi
if [[ -L $base || ! -f $base/.managed-install || -L $base/.managed-install || -L $plist ]]; then
    echo 'The project paths do not look like a managed installation. Inspect them before proceeding.' >&2
    exit 1
fi
if [[ -e $plist ]]; then
    installed_binary=$(/usr/bin/plutil -extract ProgramArguments.0 raw -o - "$plist")
    if [[ $installed_binary != "$base/bridge" ]]; then
        echo 'The LaunchAgent points to a different executable. Inspect it before proceeding.' >&2
        exit 1
    fi
fi

/bin/launchctl print "$domain" >/dev/null
if /bin/launchctl print "$domain/$label" >/dev/null 2>&1; then
    /bin/launchctl bootout "$domain/$label"
fi
rm -f "$plist" "$base/bridge" "$base/bridge.conf" "$base/bridge.channel" \
    "$base/bridge.channel.tmp" "$base/stdout.log" "$base/stderr.log"
rm -f "$base/.managed-install"
if ! rmdir "$base"; then
    printf 'Remaining files are in %s\n' "$base" >&2
fi
echo 'Removed the managed LaunchAgent and its files. Remove its test CUPS queue separately.'
