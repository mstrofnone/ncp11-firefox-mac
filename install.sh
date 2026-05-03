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

# NSS-based apps on macOS (Firefox family + Thunderbird). Each entry is
# the path to the *parent* of per-profile directories. Tor Browser is
# deliberately omitted because its DNS goes through Tor SOCKS, not the
# system resolver / /etc/resolver/bit, so the rest of this stack does
# not apply unaltered.
NSS_FAMILY_DIRS=(
    "$HOME/Library/Application Support/Firefox/Profiles"
    "$HOME/Library/Application Support/LibreWolf/Profiles"
    "$HOME/Library/Application Support/zen/Profiles"
    "$HOME/Library/Application Support/Floorp/Profiles"
    "$HOME/Library/Application Support/IceCat/Profiles"
    "$HOME/Library/Application Support/Waterfox/Profiles"
    "$HOME/Library/Thunderbird/Profiles"
)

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

# Each NSS app holds a write lock on its profile DB while running.
# Offer to quit each one cleanly instead of refusing to proceed.
NSS_APPS=(Firefox LibreWolf Zen Floorp IceCat Waterfox Thunderbird)
for app in "${NSS_APPS[@]}"; do
    if pgrep -fl "$app" >/dev/null 2>&1; then
        if [ -t 0 ] && [ "${NCP11_NONINTERACTIVE:-0}" != "1" ]; then
            read -r -p "$app is running. Quit it now? [y/N] " yn
            if [[ "$yn" =~ ^[Yy]$ ]]; then
                osascript -e "tell application \"$app\" to quit" >/dev/null 2>&1 || true
                for _ in $(seq 1 20); do
                    pgrep -fl "$app" >/dev/null 2>&1 || break
                    sleep 0.3
                done
            fi
        fi
        if pgrep -fl "$app" >/dev/null 2>&1; then
            echo "ERROR: $app is still running. Quit it (Cmd-Q) and re-run." >&2
            exit 1
        fi
    fi
done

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
apps_with_profiles=0
for profiles_root in "${NSS_FAMILY_DIRS[@]}"; do
    [ -d "$profiles_root" ] || continue
    app_label="$(basename "$(dirname "$profiles_root")")"
    found_in_app=0
    for p in "$profiles_root"/*; do
        if [ -d "$p" ] && { [ -f "$p/cert9.db" ] || [ -f "$p/pkcs11.txt" ]; }; then
            echo "==> $app_label profile: $(basename "$p")"
            register_profile "$p"
            profiles_found=$((profiles_found+1))
            found_in_app=1
        fi
    done
    [ "$found_in_app" -eq 1 ] && apps_with_profiles=$((apps_with_profiles+1))
done

if [ "$profiles_found" -eq 0 ]; then
    echo "WARNING: no NSS profiles found under any of:" >&2
    for d in "${NSS_FAMILY_DIRS[@]}"; do echo "  $d" >&2; done
fi

echo
echo "Done. Registered with $profiles_found profile(s) across $apps_with_profiles app(s)."

# End-to-end validation: launch Firefox headless and load a known-good
# .bit URL. If TLS chain validation works, Firefox writes a screenshot
# without complaining; if it fails, the screenshot file is empty/zero.
if [ "${SKIP_FIREFOX_VALIDATION:-0}" != "1" ] \
       && [ -x /Applications/Firefox.app/Contents/MacOS/firefox ]; then
    echo
    echo "==> Validating with Firefox headless ..."
    tmpdir="$(mktemp -d)"
    trap 'rm -rf "$tmpdir"' EXIT
    if /Applications/Firefox.app/Contents/MacOS/firefox \
            --headless --screenshot="$tmpdir/probe.png" \
            https://relay.testls.bit/ >/dev/null 2>&1; then
        if [ -s "$tmpdir/probe.png" ]; then
            echo "    ✓ Firefox validated relay.testls.bit"
        else
            echo "    ✗ Firefox produced empty screenshot — TLS likely failed" >&2
            echo "      Open Firefox and visit https://relay.testls.bit/ manually," >&2
            echo "      check Settings → Privacy & Security → Security Devices" >&2
            echo "      that '$MODULE_NAME' appears with one slot loaded." >&2
        fi
    else
        echo "    ✗ Firefox headless run failed" >&2
    fi
fi

echo
echo "Verify manually next time you open Firefox (or any other NSS app):"
echo "  Settings → Privacy & Security → Security Devices"
echo "  You should see '$MODULE_NAME' listed with one slot:"
echo "    'Namecoin TLS Positive Certificate Trust'"
echo
echo "Then try:"
echo "  https://relay.testls.bit/      # exercises the DNS/TLSA path"
echo "  https://explore.testls.bit/    # exercises the caAIAMessage path"
