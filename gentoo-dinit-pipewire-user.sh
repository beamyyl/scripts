#!/bin/sh
# Configure a per-user dinit manager (through Turnstile) and run PipeWire,
# PipeWire-Pulse and WirePlumber as supervised user services on Gentoo.
#
# Run this as your normal user. sudo is used only for the PAM and Turnstile
# system-service changes.
#
# This script deliberately does NOT modify XDG autostart entries.

set -eu

say() {
    printf '%s\n' "$*"
}

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

if [ "$(id -u)" -eq 0 ]; then
    die "run this as your normal user, not as root"
fi

USER_NAME=$(id -un)

for cmd in dinit dinitctl sudo; do
    command -v "$cmd" >/dev/null 2>&1 || die "$cmd is required"
done

[ "$(ps -p 1 -o comm= 2>/dev/null | tr -d ' ')" = "dinit" ] \
    || die "dinit is not PID 1"

[ -x /usr/bin/pipewire ] || die "PipeWire is not installed"
[ -x /usr/bin/pipewire-pulse ] || die "pipewire-pulse is not installed"
[ -x /usr/bin/wireplumber ] || die "WirePlumber is not installed"

PAM_MODULE=$(find /usr/lib /usr/lib64 /lib /lib64 \
    -path '*/security/pam_turnstile.so' -print -quit 2>/dev/null || true)
[ -n "$PAM_MODULE" ] || die "pam_turnstile.so is missing (emerge sys-apps/turnstile)"

CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/dinit.d"
BOOT_DIR="$CONF_DIR/boot.d"

mkdir -p "$BOOT_DIR"

# PipeWire itself does not need the session bus. Do not depend on dbus.target
# here: on a GNOME/OpenRC session the session bus is started by GNOME, not by
# the dinit user manager, and a hard dependency would leave PipeWire waiting.
cat > "$CONF_DIR/pipewire" <<'EOF'
# PipeWire daemon managed by the per-user dinit instance.
type               = process
command            = /usr/bin/pipewire
ready-notification = pipevar:PIPEWIRE_NOTIFICATION_FD
log-type           = buffer
smooth-recovery    = true
EOF

cat > "$CONF_DIR/pipewire-pulse" <<'EOF'
# PulseAudio compatibility layer.
type            = process
command         = /usr/bin/pipewire-pulse
log-type        = buffer
smooth-recovery = true
depends-on:     pipewire
EOF

cat > "$CONF_DIR/wireplumber" <<'EOF'
# PipeWire session manager.
type            = process
command         = /usr/bin/wireplumber
log-type        = buffer
smooth-recovery = true
depends-on:     pipewire
EOF

# Turnstile generates its own boot service at login. This copy only makes
# `dinit -u` useful when started manually.
cat > "$CONF_DIR/boot" <<'EOF'
# Fallback boot service for a manually started user dinit manager.
type = internal
waits-for.d = boot.d
EOF

ln -sfn ../pipewire "$BOOT_DIR/pipewire"
ln -sfn ../pipewire-pulse "$BOOT_DIR/pipewire-pulse"
ln -sfn ../wireplumber "$BOOT_DIR/wireplumber"

# Enable Turnstile at boot.
if [ ! -e /etc/dinit.d/boot.d/turnstiled ] && [ ! -e /usr/lib/dinit.d/boot.d/turnstiled ]; then
    sudo mkdir -p /etc/dinit.d/boot.d
    sudo ln -s ../turnstiled /etc/dinit.d/boot.d/turnstiled
    say "Enabled turnstiled at boot"
fi

# Make PAM start the per-user manager on login, once.
PAM_FILE=/etc/pam.d/system-login
PAM_LINE='-session        optional        pam_turnstile.so'

if ! grep -Eq '^[[:space:]]*-session[[:space:]]+optional[[:space:]]+pam_turnstile\.so([[:space:]]|$)' "$PAM_FILE"; then
    sudo cp -n "$PAM_FILE" "$PAM_FILE.before-turnstile"
    printf '%s\n' "$PAM_LINE" | sudo tee -a "$PAM_FILE" >/dev/null
    say "Added pam_turnstile to $PAM_FILE"
fi

# Make sure turnstiled is running now.
if ! sudo dinitctl -s is-started turnstiled >/dev/null 2>&1; then
    sudo dinitctl -s start turnstiled
    say "Started turnstiled"
fi

# If a user manager is already running, pick up the new services immediately.
if dinitctl -u list >/dev/null 2>&1; then
    for service in pipewire pipewire-pulse wireplumber; do
        dinitctl -u reload "$service" >/dev/null 2>&1 || true
    done

    if dinitctl -u is-started pipewire >/dev/null 2>&1; then
        dinitctl -u start pipewire-pulse >/dev/null 2>&1 || true
        dinitctl -u start wireplumber >/dev/null 2>&1 || true
    elif pgrep -u "$USER_NAME" -x pipewire >/dev/null 2>&1; then
        say "PipeWire is already running outside dinit; not starting it."
        say "Stop the other instance before dinit can manage it."
    else
        dinitctl -u start pipewire-pulse >/dev/null 2>&1 || true
        dinitctl -u start wireplumber >/dev/null 2>&1 || true
    fi

    say "User services are ready. Check with:"
    say "  dinitctl -u list"
    say "  dinitctl -u status pipewire"
    say "  pactl info"
else
    say "No per-user dinit manager is running in this session yet."
    say "Log out and back in so Turnstile can start it."
fi

say ""
say "Restart the whole PipeWire stack with:"
say "  dinitctl -u restart --force pipewire"
