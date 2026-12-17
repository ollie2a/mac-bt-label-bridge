#!/bin/bash
set -euo pipefail
umask 077

if [[ $(uname -s) != Darwin || $(id -u) == 0 || $# != 2 ]]; then
    echo 'Usage (run as your logged-in macOS user): bash install.sh BINARY CONFIG' >&2
    exit 1
fi

label=io.github.ollie2a.mac-bt-label-bridge
base="$HOME/Library/Application Support/$label"
agents="$HOME/Library/LaunchAgents"
plist="$agents/$label.plist"
domain="gui/$(id -u)"
binary=$1
config=$2

if [[ ! -f $binary || ! -x $binary || ! -f $config ]]; then
    echo 'Supply an executable bridge binary and a configuration file.' >&2
    exit 1
fi
if [[ -e $base || -L $base || -e $plist || -L $plist ]] ||
    /bin/launchctl print "$domain/$label" >/dev/null 2>&1; then
    echo 'A service or installation already exists at the project paths. Inspect it before proceeding.' >&2
    exit 1
fi
/bin/launchctl print "$domain" >/dev/null
port=$("$binary" --check-config "$config")
if ! [[ $port =~ ^[0-9]+$ ]]; then
    echo 'The binary did not return a valid configured port.' >&2
    exit 1
fi
if "$binary" --status "$config" >/dev/null 2>&1; then
    echo "Port $port is occupied. Choose an unused port in the new configuration." >&2
    exit 1
fi

mkdir -p "$agents" "$(dirname "$base")"
mkdir -m 700 "$base"
staged="$base/agent.plist"
linked=0
rollback() {
    if [[ $linked == 1 ]]; then
        /bin/launchctl bootout "$domain/$label" >/dev/null 2>&1 || true
        rm -f "$plist"
    fi
    rm -f "$staged" "$base/bridge" "$base/bridge.conf" "$base/.managed-install" \
        "$base/stdout.log" "$base/stderr.log"
    rmdir "$base" || true
}
trap rollback EXIT
/usr/bin/install -m 700 "$binary" "$base/bridge"
/usr/bin/install -m 600 "$config" "$base/bridge.conf"
/usr/bin/touch "$base/.managed-install"

# plutil escapes path values for XML, including spaces and ampersands.
/usr/bin/plutil -create xml1 "$staged"
/usr/bin/plutil -insert Label -string "$label" "$staged"
/usr/bin/plutil -insert ProgramArguments -json '[]' "$staged"
/usr/bin/plutil -insert ProgramArguments.0 -string "$base/bridge" "$staged"
/usr/bin/plutil -insert ProgramArguments.1 -string --config "$staged"
/usr/bin/plutil -insert ProgramArguments.2 -string "$base/bridge.conf" "$staged"
/usr/bin/plutil -insert RunAtLoad -bool YES "$staged"
/usr/bin/plutil -insert KeepAlive -json '{"SuccessfulExit":false}' "$staged"
/usr/bin/plutil -insert StandardOutPath -string "$base/stdout.log" "$staged"
/usr/bin/plutil -insert StandardErrorPath -string "$base/stderr.log" "$staged"
/usr/bin/plutil -lint "$staged" >/dev/null
# Link the complete plist into place without replacing an existing agent.
ln "$staged" "$plist"
linked=1
/bin/launchctl bootstrap "$domain" "$plist"
rm -f "$staged"
trap - EXIT
printf 'Installed %s. Use socket://127.0.0.1:%s for a separate test queue.\n' "$label" "$port"
printf 'Check service status with launchctl print %s/%s\n' "$domain" "$label"
