#!/bin/sh
# gentoo-dinit-user-session.sh
#
# Give every login a supervised per-user dinit instance on a Gentoo system
# where dinit is PID 1.
#
# The pieces:
#
#   turnstiled  a small system daemon that listens on a socket. PAM calls
#               pam_turnstile.so during login; that module asks turnstiled to
#               spawn `dinit --user` for the logging-in user. turnstiled then
#               keeps track of the instance until the last login session ends.
#
#   PAM         /etc/pam.d/system-login has to call pam_turnstile.so. The
#               leading "-" below marks the line as optional, so a broken or
#               missing module can never lock you out of the machine.
#
#   boot.d      Turnstile starts the user manager with a generated boot
#               service that does a waits-for on ~/.config/dinit.d/boot.d.
#               Every service linked from that directory starts with the
#               user manager; the login itself is not blocked by them.
#
# This script does exactly those three things, plus dropping one fully
# commented example service in place so you have something to play with.
#
# It deliberately does NOT:
#   - install or configure PipeWire, WirePlumber, or any other daemon;
#   - touch ~/.config/autostart or any other XDG autostart mechanism;
#   - enable the example service (you decide if and when it should run).
#
# Run it as your normal user. sudo is used only for the two system changes
# (enabling turnstiled at boot and editing the PAM file).

set -eu

say() {
    printf '%s\n' "$*"
}

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

# ---------------------------------------------------------------------------
# Sanity checks
# ---------------------------------------------------------------------------

# Everything user-specific in this script is based on $HOME and the current
# user, so running it through sudo directly would set up root's session.
if [ "$(id -u)" -eq 0 ]; then
    die "run this as your normal user, not as root"
fi

for cmd in dinit dinitctl sudo grep; do
    command -v "$cmd" >/dev/null 2>&1 || die "$cmd is required"
done

# The whole design assumes dinit owns PID 1, because that is what provides
# the `dinitctl -s` (system) side that starts turnstiled.
[ "$(ps -p 1 -o comm= 2>/dev/null | tr -d ' ')" = "dinit" ] \
    || die "dinit is not PID 1"

# pam_turnstile.so may live in any of the usual multiarch directories.
PAM_MODULE=$(find /usr/lib /usr/lib64 /lib /lib64 \
    -path '*/security/pam_turnstile.so' -print -quit 2>/dev/null || true)
[ -n "$PAM_MODULE" ] \
    || die "pam_turnstile.so is missing (emerge sys-apps/turnstile)"

# ---------------------------------------------------------------------------
# 1. Enable turnstiled at boot
# ---------------------------------------------------------------------------

# `dinitctl enable` creates a symlink in the waits-for.d directory of the
# boot service. On Gentoo that is /etc/dinit.d/boot.d. A service that is
# already linked elsewhere (e.g. a package-provided link under /usr/lib)
# must not be linked twice.
if [ ! -e /etc/dinit.d/boot.d/turnstiled ] \
    && [ ! -e /usr/lib/dinit.d/boot.d/turnstiled ]; then
    sudo mkdir -p /etc/dinit.d/boot.d
    sudo dinitctl -s enable turnstiled
    say "Enabled turnstiled at boot"
fi

# Enabling only affects future boots. Start it now too, so the very next
# login can already use the per-user manager.
if ! sudo dinitctl -s is-started turnstiled >/dev/null 2>&1; then
    sudo dinitctl -s start turnstiled
    say "Started turnstiled"
fi

# ---------------------------------------------------------------------------
# 2. Hook Turnstile into the PAM session stack
# ---------------------------------------------------------------------------

PAM_FILE=/etc/pam.d/system-login
PAM_LINE='-session        optional        pam_turnstile.so'

# Only append the line if it is not already there, so the script can be run
# as often as you like. Keep a copy of the original file the first time.
if ! grep -Eq '^[[:space:]]*-session[[:space:]]+optional[[:space:]]+pam_turnstile\.so([[:space:]]|$)' "$PAM_FILE"; then
    sudo cp -n "$PAM_FILE" "$PAM_FILE.before-turnstile"
    printf '%s\n' "$PAM_LINE" | sudo tee -a "$PAM_FILE" >/dev/null
    say "Added pam_turnstile to $PAM_FILE"
fi

# ---------------------------------------------------------------------------
# 3. Prepare the user service directory and an example service
# ---------------------------------------------------------------------------

CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/dinit.d"
BOOT_DIR="$CONF_DIR/boot.d"

# Turnstile creates boot.d itself, but doing it here makes the layout
# obvious and lets `dinit -u` work for a quick manual test as well.
mkdir -p "$BOOT_DIR"

# The example is written only once, so any edits you make are never
# overwritten by a later run of this script.
if [ ! -e "$CONF_DIR/example" ]; then
    cat > "$CONF_DIR/example" <<'EOF'
# Example per-user dinit service.
#
# Service files for the user manager live in ~/.config/dinit.d. Turnstile
# passes that directory to dinit with --services-dir, so a file here can be
# started with `dinitctl -u start example`.
#
# Everything below is a comment except for the handful of real directives
# at the end. Read the comments, then copy this file and change the command.

# --- service name and type -------------------------------------------------
#
# The file name *is* the service name: this file is called "example", so the
# service is called "example" in dinitctl output.
#
# type = process runs exactly one long-lived process and supervises it. Other
# useful types are "bgprocess" (dinit does not wait for readiness; use it for
# daemons that only fork), "scripted" (a start script plus a stop script),
# and "internal" (no process at all, used for grouping other services).
type = process

# --- what to run -----------------------------------------------------------
#
# This is a shell loop on purpose: it keeps running, prints a line every
# minute, and therefore demonstrates both supervision and log capture.
# Replace it with the real daemon you want the user manager to supervise,
# for example:
#
#     command = /usr/bin/mpd --no-daemon
#
# dinit splits the value into arguments itself. Use double quotes to group
# words into one argument (dinit does not treat single quotes specially).
# One difference from a shell: dinit expands $NAME in command lines, so a
# literal dollar sign has to be written as $$ - that is why the command
# substitution below says $$(date) instead of $(date).
command = /bin/sh -c "while :; do echo example service alive: $$(date); sleep 60; done"

# --- log handling ----------------------------------------------------------
#
# log-type = buffer keeps the last chunk of output in memory; read it with
# `dinitctl -u catlog example`. The other common choice is
# `log-type = file` together with `logfile = /path/to/file`.
log-type = buffer

# --- restart behaviour -----------------------------------------------------
#
# smooth-recovery = true means: if the process dies unexpectedly, restart it
# after a short delay without marking the service as failed. Set it to false
# (or omit it) if a crash should stay visible as a failed service.
smooth-recovery = true

# --- dependencies ----------------------------------------------------------
#
# Uncomment and adapt these if your service needs something else first.
#
# depends-on:      hard dependency - the other service must be started, and
#                  stopping it also stops this service.
# waits-for:       soft dependency - dinit starts the other service but this
#                  service still starts if the dependency fails.
# after / before:  ordering only, no start/stop relationship.
#
#     depends-on: pipewire
#     waits-for:  network-online
#
# --- environment -----------------------------------------------------------
#
# Services inherit the environment of the user manager. Use env-file to add
# variables from a file, or set individual ones like this:
#
#     env-file = %HOME%/.config/example.env
#     env VAR1 = value1
#
# --- other useful directives ----------------------------------------------
#
# working-dir = %HOME%
# restart = true          # keep restarting even after a clean exit
# restart-delay = 5       # seconds to wait between restarts
# stop-timeout = 10       # seconds before a stuck process is killed
# options = starts-on-console
EOF
    say "Wrote example service to $CONF_DIR/example (not enabled)"
fi

# ---------------------------------------------------------------------------
# Done - tell the user what to do next
# ---------------------------------------------------------------------------

say ""
if dinitctl -u list >/dev/null 2>&1; then
    say "A per-user dinit manager is already running in this session."
    say "The example service is available immediately, without logging out:"
    say ""
    say "  dinitctl -u start example     # start it"
    say "  dinitctl -u status example    # show its state and PID"
    say "  dinitctl -u catlog example    # read its buffered output"
    say "  dinitctl -u stop example      # stop it"
else
    say "Turnstile is set up. Log out and back in to start the user manager,"
    say "then check it with:"
    say ""
    say "  dinitctl -u list"
fi

say ""
say "To start the example automatically at every login:"
say "  ln -s ../example \"$BOOT_DIR/example\""
say ""
say "To undo the automatic login hook later:"
say "  sudo sed -i '/pam_turnstile\\.so/d' $PAM_FILE"
say "  sudo dinitctl -s disable turnstiled"
