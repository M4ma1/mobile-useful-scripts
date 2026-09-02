#!/bin/bash
# trollstore_install.sh
#
# Copies a locally-built .ipa to a jailbroken iPhone over scp, then
# triggers a TrollStore install via the "uiopen apple-magnifier://install"
# URL-scheme trick -- so you don't have to do it by hand every rebuild.
#
# TrollStore's URL installer does an NSURLSession *download* of whatever
# URL you hand it, and URLSessionDownloadTask flatly does not support
# file:// (that's the "-1002 unsupported URL" error) -- it needs a real
# http(s) URL. So this ensures python3 is on the device (installing it via
# apt-get if it's missing), starts a tiny HTTP server bound to 127.0.0.1
# with it, serving the folder the ipa was copied into, and points the
# installer at that loopback URL instead of the file path directly.
#
# Usage:
#   ./trollstore_install.sh path/to/App.ipa [user@host] [ssh-port] [http-port]
#
# Auth: if the INSTALL_PASS env var is set, it's used to answer ssh/scp's
# password prompts non-interactively for every step (via sshpass -- must
# be installed locally, e.g. `brew install hudochenkov/sshpass/sshpass`).
# If INSTALL_PASS is unset, falls back to whatever ssh/scp would normally
# do (key-based auth, or an interactive password prompt per step).
#
#   INSTALL_PASS='yourpassword' ./trollstore_install.sh ipa/DocSign.ipa root@iphone.local

set -euo pipefail

print_usage() {
    cat <<USAGE
Usage: $0 [-h] path/to/App.ipa [user@host] [ssh-port] [http-port]

Copies a locally-built .ipa to a jailbroken iPhone over scp, then triggers
a TrollStore install via the "uiopen apple-magnifier://install" URL-scheme
trick, serving the ipa over a loopback HTTP server on the device itself
(TrollStore's installer needs a real http(s) URL -- a file:// URL fails
with "-1002 unsupported URL"). Installs python3 on the device via apt-get
if it isn't already there.

Arguments:
  path/to/App.ipa   Required. The ipa to install.
  user@host         SSH target on the device. Default: root@iphone.local
  ssh-port          SSH port. Default: 22
  http-port         Loopback HTTP port used on the device. Default: 8080

Environment:
  INSTALL_PASS   If set, answers ssh/scp's password prompts automatically
                 (via sshpass) instead of prompting interactively for each
                 of this script's several ssh/scp calls. Requires sshpass
                 to be installed locally (brew install
                 hudochenkov/sshpass/sshpass). If unset, falls back to
                 whatever ssh/scp would normally do (key-based auth, or
                 an interactive password prompt per step).

Options:
  -h, --help   Show this help and exit.

Example:
  INSTALL_PASS='yourpassword' $0 ipa/DocSign.ipa root@iphone.local
USAGE
}

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
    print_usage
    exit 0
fi

if [ $# -lt 1 ]; then
    print_usage >&2
    exit 1
fi

IPA_PATH="$1"
DEVICE_HOST="${2:-root@iphone.local}"
SSH_PORT="${3:-22}"
HTTP_PORT="${4:-8080}"

if [ ! -f "$IPA_PATH" ]; then
    echo "No such file: $IPA_PATH" >&2
    exit 1
fi

# ---- dependency preflight --------------------------------------------------

echo "-- checking dependencies --"
DEPS_OK=1

if command -v ssh >/dev/null 2>&1; then
    echo "  OK   ssh"
else
    echo "  FAIL ssh -- not found (should be preinstalled on macOS; check your PATH)"
    DEPS_OK=0
fi

if command -v scp >/dev/null 2>&1; then
    echo "  OK   scp"
else
    echo "  FAIL scp -- not found (should be preinstalled on macOS; check your PATH)"
    DEPS_OK=0
fi

if [ -n "${INSTALL_PASS:-}" ]; then
    if command -v sshpass >/dev/null 2>&1; then
        echo "  OK   sshpass (INSTALL_PASS is set)"
    else
        echo "  FAIL sshpass -- INSTALL_PASS is set but sshpass isn't installed (brew install hudochenkov/sshpass/sshpass)"
        DEPS_OK=0
    fi
else
    echo "  --   sshpass not needed (INSTALL_PASS is unset -- falling back to normal ssh/scp auth)"
fi

if [ "$DEPS_OK" -ne 1 ]; then
    echo "" >&2
    echo "Missing dependencies above -- install them and retry." >&2
    exit 1
fi

# ---- password handling (INSTALL_PASS env var, via sshpass) ---------------

SSHPASS_WRAP=()
if [ -n "${INSTALL_PASS:-}" ]; then
    # -e reads the password from the SSHPASS env var specifically, not an
    # arbitrary name -- re-export under that name rather than putting the
    # password on the command line (sshpass -p would show up in `ps`).
    export SSHPASS="$INSTALL_PASS"
    SSHPASS_WRAP=(sshpass -e)
fi

SSH_OPTS=(-p "$SSH_PORT" -o StrictHostKeyChecking=accept-new)
SCP_OPTS=(-P "$SSH_PORT" -o StrictHostKeyChecking=accept-new)

run_ssh() {
    "${SSHPASS_WRAP[@]}" ssh "${SSH_OPTS[@]}" "$DEVICE_HOST" "$@"
}
run_scp() {
    "${SSHPASS_WRAP[@]}" scp "${SCP_OPTS[@]}" "$@"
}

# ---- the actual install flow ----------------------------------------------

APP_NAME=$(basename "$IPA_PATH" .ipa)
# Random suffix so re-installing the same app name doesn't collide with
# (or get mistaken for) a stale copy already sitting on the device.
RANDOM_SUFFIX=$(( RANDOM % 900000 + 100000 ))
REMOTE_NAME="${APP_NAME}-${RANDOM_SUFFIX}.ipa"
REMOTE_DIR="/var/mobile/Downloads/trollstore-serve"
REMOTE_TMP="/tmp/${REMOTE_NAME}"
REMOTE_FINAL="${REMOTE_DIR}/${REMOTE_NAME}"
PID_FILE="/tmp/trollstore-serve-http.pid"

echo "-- copying ${IPA_PATH} -> ${DEVICE_HOST}:${REMOTE_TMP} --"
run_scp "$IPA_PATH" "${DEVICE_HOST}:${REMOTE_TMP}"

echo "-- moving into place and fixing ownership --"
run_ssh bash -s <<EOF
set -e
mkdir -p "$REMOTE_DIR"
mv "$REMOTE_TMP" "$REMOTE_FINAL"
chown mobile:mobile "$REMOTE_FINAL"
chmod 644 "$REMOTE_FINAL"
EOF

echo "-- ensuring python3 is available, and (re)starting the loopback HTTP server (port ${HTTP_PORT}) --"
run_ssh bash -s <<EOF
set -e

# Kill any leftover server from a previous run of this script first, so
# re-running doesn't fail with "address already in use".
if [ -f "$PID_FILE" ]; then
    kill "\$(cat "$PID_FILE")" 2>/dev/null || true
    rm -f "$PID_FILE"
fi

if ! command -v python3 >/dev/null 2>&1; then
    echo "python3 not found -- installing via apt-get..."
    apt-get update
    apt-get install -y python3
fi

nohup python3 -m http.server ${HTTP_PORT} --bind 127.0.0.1 --directory "$REMOTE_DIR" \
    > /tmp/trollstore-serve-http.log 2>&1 &
echo \$! > "$PID_FILE"
disown
sleep 1
EOF

echo "-- triggering TrollStore install --"
run_ssh "uiopen \"apple-magnifier://install?url=http://127.0.0.1:${HTTP_PORT}/${REMOTE_NAME}\""

echo "Done. TrollStore should have opened on the device with an install prompt for ${REMOTE_NAME}."

# Stops the loopback server on the device whichever way this script ends --
# the 60s wait below runs out, or Ctrl-C is pressed during it, or anything
# earlier failed under `set -e`. EXIT alone is enough to cover all of
# those in bash, so there's no separate INT/TERM trap (and no risk of this
# running twice).
cleanup_remote_server() {
    echo ""
    echo "-- stopping loopback HTTP server on device --"
    run_ssh "kill \$(cat '$PID_FILE') 2>/dev/null; rm -f '$PID_FILE'" 2>/dev/null || true
}
trap cleanup_remote_server EXIT

echo "Waiting up to 60s for the install download to finish (Ctrl-C to stop the server sooner)..."
sleep 60
