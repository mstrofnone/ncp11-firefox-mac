#!/usr/bin/env bash
# Installs ncp11 (Namecoin TLS PKCS#11 module) into Firefox profiles on macOS.
#
# Idempotent: re-running cleanly upgrades/re-points the dylib reference and
# re-registers the module with every Firefox profile under
# ~/Library/Application Support/Firefox.
#
# Prerequisites:
#   - encaya running on http://127.127.127.127  (see https://github.com/namecoin/encaya)
#   - ncdns running on 127.0.0.1:5354 with /etc/resolver/bit configured
#   - Firefox NOT currently running (modutil holds a write lock on the NSS DB)
#   - libncp11.dylib already built next to this script (see README)
#   - NSS tools (modutil) installed via Homebrew: `brew install nss`
#
# By default the dylib lives in-place inside the workspace, owned by the user.
# To install system-wide under /usr/local/namecoin (requires sudo), run with:
#   NCP11_SYSTEM_INSTALL=1 sudo -E <path-to-workspace>/ncp11/runtime/install.sh

set -euo pipefail

WORKSPACE="$(cd "$(dirname "$0")/.." && pwd)"
DYLIB_SRC="$WORKSPACE/libncp11.dylib"

if [ "${NCP11_SYSTEM_INSTALL:-0}" = "1" ]; then
  INSTALL_DIR="/usr/local/namecoin"
  DYLIB_DST="$INSTALL_DIR/libncp11.dylib"
else
  # Use the workspace location directly. modutil records an absolute path
  # into pkcs11.txt; Firefox dlopens it from there.
  DYLIB_DST="$DYLIB_SRC"
fi

MODULE_NAME="Namecoin TLS Certificate Trust"
FIREFOX_DIR="$HOME/Library/Application Support/Firefox"
PROFILES_DIR="$FIREFOX_DIR/Profiles"

MODUTIL="$(command -v modutil || true)"
if [ -z "$MODUTIL" ]; then
  for cand in /opt/homebrew/opt/nss/bin/modutil /usr/local/opt/nss/bin/modutil; do
    if [ -x "$cand" ]; then MODUTIL="$cand"; break; fi
  done
fi
if [ -z "$MODUTIL" ]; then
  echo "ERROR: modutil not found. Install with: brew install nss" >&2
  exit 1
fi

if [ ! -f "$DYLIB_SRC" ]; then
  echo "ERROR: libncp11.dylib not found at $DYLIB_SRC" >&2
  echo "Build it with:" >&2
  echo "  cd $WORKSPACE && CGO_ENABLED=1 go build -buildmode c-shared -o libncp11.dylib" >&2
  exit 1
fi

if pgrep -fl "Firefox" >/dev/null 2>&1; then
  echo "ERROR: Firefox is running. Quit it first (Cmd-Q on the Firefox menu) then rerun." >&2
  exit 1
fi

if [ "${NCP11_SYSTEM_INSTALL:-0}" = "1" ]; then
  echo "==> Installing libncp11.dylib to $DYLIB_DST (system mode)"
  mkdir -p "$INSTALL_DIR"
  install -m 0755 "$DYLIB_SRC" "$DYLIB_DST"
else
  echo "==> Using in-workspace dylib: $DYLIB_DST"
fi

# Helper: register the module with one profile.
# - removes any prior entry with the same name (idempotent re-install)
# - adds it back referring to the canonical install path
register_profile() {
  local profile_dir="$1"
  local profile_name
  profile_name="$(basename "$profile_dir")"
  echo "==> Registering ncp11 with Firefox profile: $profile_name"

  # If a previous registration exists, remove it. modutil exits non-zero
  # when the module isn't present; that's fine, ignore it.
  echo "    - removing any prior registration (ignored if absent)"
  "$MODUTIL" -dbdir "sql:$profile_dir" -delete "$MODULE_NAME" -force >/dev/null 2>&1 || true

  echo "    - adding '$MODULE_NAME' -> $DYLIB_DST"
  "$MODUTIL" -dbdir "sql:$profile_dir" \
             -add "$MODULE_NAME" \
             -libfile "$DYLIB_DST" \
             -force

  # Confirm:
  if "$MODUTIL" -dbdir "sql:$profile_dir" -list 2>/dev/null | grep -q "$MODULE_NAME"; then
    echo "    ✓ registered"
  else
    echo "    ✗ FAILED to register in $profile_name" >&2
    return 1
  fi
}

shopt -s nullglob
profiles_found=0
for p in "$PROFILES_DIR"/*; do
  # only directories that look like Firefox profiles (have a cert9.db
  # or a pkcs11.txt, the SQL NSS DB markers)
  if [ -d "$p" ] && { [ -f "$p/cert9.db" ] || [ -f "$p/pkcs11.txt" ]; }; then
    register_profile "$p"
    profiles_found=$((profiles_found+1))
  fi
done

if [ "$profiles_found" -eq 0 ]; then
  echo "WARNING: no Firefox profiles with NSS databases found under $PROFILES_DIR" >&2
fi

echo
echo "Done. Registered with $profiles_found Firefox profile(s)."
echo
echo "Verify next time you open Firefox:"
echo "  Settings → Privacy & Security → Security Devices"
echo "  You should see '$MODULE_NAME' listed with one slot:"
echo "    'Namecoin TLS Positive Certificate Trust'"
echo
echo "Then try:  https://nf.bit/   (or any .bit site with a TLSA record)"
