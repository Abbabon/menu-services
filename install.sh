#!/bin/sh
# Builds, installs ~/Applications/MenuServices.app, links the CLI and (re)loads the launchd agent.
set -e
cd "$(dirname "$0")"
label=com.abbabon.menu-services
agent="gui/$(id -u)/$label"

# Stop the agent first. bootout returns before the job is gone; bootstrap fails with error 5 until it is.
launchctl bootout "$agent" 2>/dev/null || true
for _ in 1 2 3 4 5 6 7 8 9 10; do
  launchctl print "$agent" >/dev/null 2>&1 || break
  sleep 1
done

swift build -c release -q
app=~/Applications/MenuServices.app
rm -rf "$app" && mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$(swift build -c release --show-bin-path)/MenuServices" "$app/Contents/MacOS/MenuServices"
icons=$(mktemp -d)/MenuServices.iconset
swift app/make-icon.swift "$icons" && iconutil -c icns "$icons" -o "$app/Contents/Resources/MenuServices.icns"
cp app/Info.plist "$app/Contents/Info.plist"
# A stable Apple identity keeps privacy grants across rebuilds; ad-hoc makes macOS ask again each time.
# By hash, since names can repeat; `-v` still lists revoked certificates, so drop those.
ids=$(security find-identity -p codesigning -v | grep -v REVOKED || true)
identity=$(echo "$ids" | awk '/Apple Development/ {print $2; exit}')
[ -n "$identity" ] || identity=$(echo "$ids" | awk '/Apple Distribution/ {print $2; exit}')
codesign --force --sign "${identity:--}" "$app"
echo "built $app (signed: ${identity:-ad-hoc})"

mkdir -p ~/.local/bin ~/.config/menu-services/modules ~/.local/state/menu-services ~/Library/LaunchAgents
pwd -P > ~/.config/menu-services/repo   # where `menu-services export` finds this repo
ln -sf "$app/Contents/MacOS/MenuServices" ~/.local/bin/menu-services
sed "s|__HOME__|$HOME|g" launchd/$label.plist > ~/Library/LaunchAgents/$label.plist
launchctl bootstrap "gui/$(id -u)" ~/Library/LaunchAgents/$label.plist
echo "agent loaded; log: ~/.local/state/menu-services/app.log"
echo "CLI: ~/.local/bin/menu-services (make sure ~/.local/bin is on PATH)"
