#!/bin/sh
# Builds Glide and installs it into /Applications, replacing the previous copy.
#
#   ./install.sh            build, install, relaunch if it was running
#   ./install.sh --no-run   build and install only, leave it stopped
#
# Set GLIDE_APP_DIR to install somewhere else:
#   GLIDE_APP_DIR=~/Applications ./install.sh
#
# The build is signed (build.sh picks a Developer ID / Apple Development
# identity) so the Accessibility and Input Monitoring grants survive rebuilds.
# With no signing identity the app is ad-hoc signed and macOS will forget the
# permission after every reinstall.
set -eu
cd "$(dirname "$0")"

APP_NAME=Glide.app
DEST_DIR=${GLIDE_APP_DIR:-/Applications}
DEST="$DEST_DIR/$APP_NAME"
RUN=1
[ "${1:-}" = "--no-run" ] && RUN=0

# 1. build + sign into ./Glide.app
./build.sh

# 2. stop the running copy. A replaced bundle leaves the old process alive, and
#    while Glide owns the pointer it is holding the Mac cursor frozen, so stop it
#    properly (it restores the pointer on SIGTERM). Work from PIDs: a broad
#    pattern would also match an install in another directory.
was_running=0
pids=""
for pat in "$DEST/Contents/MacOS/glide" "$PWD/$APP_NAME/Contents/MacOS/glide"; do
    found=$(pgrep -f "$pat" 2>/dev/null || true)
    if [ -n "$found" ]; then
        was_running=1
        pids="$pids $found"
    fi
done
if [ "$was_running" = 1 ]; then
    kill -TERM $pids 2>/dev/null || true
    i=0
    alive=""
    while :; do
        alive=""
        for p in $pids; do
            kill -0 "$p" 2>/dev/null && alive="$alive $p"
        done
        [ -z "$alive" ] && break
        i=$((i + 1))
        [ "$i" -gt 25 ] && break          # 5 s
        sleep 0.2
    done
    [ -n "$alive" ] && kill -KILL $alive 2>/dev/null || true
    echo "stopped the running copy"
fi

# 3. replace the bundle (create the target dir first, then test writability)
mkdir -p "$DEST_DIR" 2>/dev/null || true
SUDO=
if [ ! -w "$DEST_DIR" ]; then
    SUDO=sudo
    echo "$DEST_DIR is not writable by $(whoami); using sudo"
fi
$SUDO rm -rf "$DEST"
$SUDO ditto "$APP_NAME" "$DEST"

# 4. verify
if codesign --verify --deep --strict "$DEST" 2>/dev/null; then
    who=$(codesign -dv "$DEST" 2>&1 | sed -n 's/^Authority=//p' | head -1)
    echo "installed $DEST"
    [ -n "$who" ] && echo "  signed: $who"
else
    echo "warning: signature did not verify on the installed copy" >&2
    echo "         macOS may refuse Accessibility until you re-grant it." >&2
fi

# 5. let Launch Services notice the new bundle
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -f "$DEST" >/dev/null 2>&1 || true

if [ "$RUN" = 1 ]; then
    if [ "$was_running" = 1 ] || [ "${GLIDE_AUTOSTART:-0}" = 1 ]; then
        open "$DEST"
        echo "launched"
    else
        echo "launch with: open \"$DEST\""
    fi
fi
