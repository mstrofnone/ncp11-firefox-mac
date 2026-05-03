# ncp11 NSS installer for macOS (+ encaya patches)

Glue scripts and patches for getting [namecoin/ncp11](https://github.com/namecoin/ncp11)
to actually resolve `.bit` HTTPS in **every NSS-based app on macOS** —
Firefox, LibreWolf, Zen, Floorp, IceCat, Waterfox, Thunderbird — in 2026.

> Tor Browser is intentionally out of scope: its DNS goes through Tor
> SOCKS rather than the macOS resolver, so the rest of the Namecoin TLS
> stack (`ncdns` + `/etc/resolver/bit`) doesn't apply unaltered.

The upstream README sketches the right idea ("Build ncp11, register it as a
PKCS#11 module") but skips macOS-specific footguns and assumes a healthier
encaya than you'll get from a fresh `go install`. This repo collects what
I had to figure out to make `https://relay.testls.bit/` and
`https://explore.testls.bit/` validate cleanly in Firefox, Chrome and Safari
on Apple Silicon.

## Browser support matrix

| Browser | Trust store | DNS | Setup |
| --- | --- | --- | --- |
| Safari | macOS Keychain | system + `/etc/resolver/bit` | [`encaya-macos-installer`](https://github.com/mstrofnone/encaya-macos-installer) |
| Chrome / Edge / Brave / Arc / Vivaldi / Opera | macOS Keychain | system + `/etc/resolver/bit` | [`encaya-macos-installer`](https://github.com/mstrofnone/encaya-macos-installer) |
| Firefox / LibreWolf / Zen / Floorp / IceCat / Waterfox | NSS (per profile) | system + `/etc/resolver/bit` | [`encaya-macos-installer`](https://github.com/mstrofnone/encaya-macos-installer) **+ this repo** |
| Thunderbird | NSS (per profile) | system + `/etc/resolver/bit` | [`encaya-macos-installer`](https://github.com/mstrofnone/encaya-macos-installer) + this repo |
| Tor Browser | NSS (per profile) | Tor SOCKS, **not** the system resolver | both repos + extra Tor-specific wiring (out of scope here) |

## What's in here

- `install.sh` — idempotent installer that registers ncp11 with every
  NSS profile of every NSS-based app it finds under
  `~/Library/Application Support/`. Works against an in-workspace
  `libncp11.dylib` by default; set `NCP11_SYSTEM_INSTALL=1` to install
  system-wide under `/usr/local/namecoin/`. Offers to quit running NSS
  apps cleanly via AppleScript instead of refusing to proceed.

  After registration the script also runs Firefox headless against
  `https://relay.testls.bit/` and asserts the screenshot is non-empty,
  giving you a real end-to-end signal rather than just "modutil reported
  success". Set `SKIP_FIREFOX_VALIDATION=1` to skip it (e.g. on a
  Thunderbird-only system without Firefox installed).

- `encaya-lookupDNS-host-fallback.patch` — drop this onto a clean
  [namecoin/encaya](https://github.com/namecoin/encaya) checkout
  before `go install`. See "Bug 2" below.

  > **Status:** an upstream PR with the same fix (plus INFO-level
  > decision-tree logging) is open at
  > [namecoin/encaya#81](https://github.com/namecoin/encaya/pull/81).
  > Once it merges, this patch becomes redundant — build encaya from
  > upstream `master` and skip the patch step entirely.

## Prerequisites

You need the rest of the Namecoin TLS stack working first (this script
only handles the Firefox piece):

1. `namecoind` synced and running with RPC enabled.
2. `ncdns` listening on `127.0.0.1:5354` for the `.bit` zone.
3. `encaya` listening on `127.127.127.127:80` and `:443` (with the
   patches below applied — see "Bugs encountered").
4. `/etc/resolver/bit` configured (so macOS routes `.bit` DNS to ncdns).
5. Encaya root CA imported into the System Keychain trusted for SSL
   (covers Safari + every Chromium browser; ncp11 covers Firefox).
6. NSS tools installed: `brew install nss`.

## Building libncp11.dylib

The ncp11 README says "use the experimental Namecoin branches" without
naming them. The CI config makes it explicit:

```bash
# 1. Prepare pkcs11mod (sibling of ncp11 — the build expects this layout)
git clone https://github.com/namecoin/pkcs11mod.git
cd pkcs11mod
git checkout api-fork-1.1.1.5
go mod init github.com/namecoin/pkcs11mod
go mod edit -replace github.com/miekg/pkcs11=github.com/namecoin/pkcs11@master-1.1.1.4
go mod tidy
go generate ./...
go mod tidy
cd ..

# 2. Build ncp11
git clone https://github.com/namecoin/ncp11.git
cd ncp11
go mod init github.com/namecoin/ncp11
go mod edit -replace github.com/miekg/pkcs11=github.com/namecoin/pkcs11@master-1.1.1.4 \
            -replace github.com/namecoin/pkcs11mod=../pkcs11mod
go mod tidy
CGO_ENABLED=1 go build -buildmode c-shared -o libncp11.dylib
```

The `-replace` directives are required in BOTH modules. Without them you
get either "module pkcs11mod found but does not contain package p11mod"
or API-mismatch errors deep inside `pkcs11mod.go`. Pinning
`github.com/namecoin/pkcs11@master-1.1.1.4` matches the `miekg/pkcs11`
API that pkcs11mod's `api-fork-1.1.1.5` branch was written against.

The build prints two harmless ld warnings (`ignoring duplicate libraries:
'-lpkcs11_exported'` and `search path '/usr/local/lib/' not found`).
Ignore them; the dylib is fine.

## Installing into Firefox

After `libncp11.dylib` is built next to this script:

```bash
# Quit Firefox first — modutil takes a write lock on the NSS DB.
<path-to-workspace>/ncp11/runtime/install.sh
```

Output should end with `Registered with N Firefox profile(s)` where N
matches the number of profiles you actually use.

Verify in Firefox: **Settings → Privacy & Security → Security Devices**.
You should see `Namecoin TLS Certificate Trust` with one slot
(`Namecoin TLS Positive Certificate Trust`) loaded.

## Bugs encountered (and what fixed them)

### Bug 1 — encaya silently uses port 53 instead of `dnsport=5354`

Out of the box, encaya's TOML parser does not honour the `dnsport` /
`dnsaddress` keys under the `[encaya]` section in `encaya.conf`. It
defaults to `:53` (with no listener on a typical macOS box) and every
`/aia` and `/lookup` call returns HTTP 500 with an empty body.

`encaya.log` only shows `Listeners started` because debug-level lines
are filtered by the default INFO severity, so this is invisible until
you run encaya in foreground with `-xlog.severity=DEBUG`. Then you see:

```
qlib error: Dialing 127.0.0.1:53 failed: dial tcp 127.0.0.1:53: connect: connection refused
```

**Fix**: pass the values as CLI flags in your `start-encaya.sh`:

```sh
exec /usr/local/sbin/encaya \
    -conf=/usr/local/var/encaya/encaya.conf \
    -encaya.dnsport=5354 \
    -encaya.dnsaddress=127.0.0.1 \
    -service.chroot=/ \
    -service.uid=600 \
    -service.gid=600
```

### Bug 2 — encaya only queries `*.<domain> TLSA`

Even with bug 1 fixed, encaya's `lookupDNS` only issues a query for the
classic DANE wildcard form `*.<domain> TLSA`, expecting ncdns to expand
that to cover `_443._tcp.<domain>` etc. But some Namecoin records (e.g.
`testls.bit`) put their `tls` array at the host map level, not nested
under `_tcp/_443/`. ncdns then publishes the TLSA at `<domain> IN TLSA`
directly, and the wildcard query NXDOMAINs.

Without a TLSA, encaya returns no AIA cert, browsers can't chain back
to the Encaya root, and you get `SEC_ERROR_UNKNOWN_ISSUER` (Firefox) /
`ERR_CERT_AUTHORITY_INVALID` (Chrome).

**Fix**: `encaya-lookupDNS-host-fallback.patch` (in this repo). It
refactors `lookupDNS` so it queries BOTH `*.<domain>` AND `<domain>`,
then merges the Answer sections before iterating.

> Tracking upstream: [namecoin/encaya#81](https://github.com/namecoin/encaya/pull/81).
> Once that PR merges, the upstream binary already has this fix and
> the patch step below is unnecessary.

```bash
cd /path/to/encaya
patch -p1 < /path/to/encaya-lookupDNS-host-fallback.patch
go install ./...
sudo install -m 0755 ~/go/bin/encaya /usr/local/sbin/encaya
sudo launchctl kickstart -k system/com.namecoin.encaya
```

Smoke test (expects 200 OK with a 865-byte DER body, NOT 404 or 500):

```bash
PUBB64='<base64url SPKI of the cert the .bit server serves>'
curl -is "http://127.127.127.127/aia?domain=relay.testls.bit&pubb64=$PUBB64"
```

In real browsing you don't supply `pubb64` manually — the AIA URL the
server's leaf cert points at already contains the right value as a
query string, and Firefox/Chrome just GET it.

### Bug 3 — noisy log spam from `p11trustmod` (cosmetic)

ncp11's `p11trustmod` logs `Error unmarshaling X.509 serial number: asn1:
structure error: ...` every time NSS asks it about an issuer it doesn't
know. This is harmless: the function returns "no match" and Firefox falls
back to its built-in trust store. But it floods
`~/Library/Application Support/ncp11.log`. Not patched here; mention it
because the log noise looks alarming if you're debugging.

## License

The shell script and patch are MIT. Underlying ncp11/encaya/pkcs11mod
are LGPLv2.1+ (per upstream).
