# MITM CA System Trust (KernelSU module)

Trust your interception proxy's CA certificate system-wide on a rooted
Android device — for Proxyman, Charles Proxy, Burp Suite, mitmproxy, and
friends. No app modifications, no per-app config.

## How it works

At every boot the module rebuilds a merged trust store for **both** system
trust locations Android 14+ actually consults:

- `/apex/com.android.conscrypt/cacerts` (the one most guides miss)
- `/system/etc/security/cacerts`

Each store is merged from **its own** stock directory, because the two are
not identical (the system store carries OEM certificates the APEX store
lacks, and vice versa). The result is bind-mounted only after it has been
verified: right mount source, right file count, every byte identical to the
staged copy. If verification fails the bind is removed again, so a failed
boot leaves the stock stores visible instead of a partial or empty one.

Merging is **additive only**: stock certificates are copied through
untouched. A staged file whose name collides with a *different* stock
certificate is skipped with a warning in the module log. The system
partition is never modified; removing the module + rebooting restores
stock TLS trust completely.

Filenames follow Android's `<subject_hash_old>.0` convention and are
computed **on the device** by `hash-cert.sh` (pure shell + BusyBox:
DER walk, MD5, byte-swap — verified byte-identical against
`openssl x509 -subject_hash_old`). No binaries, no openssl needed
on the phone.

## Install

1. In the KernelSU manager: Modules → Install from storage → pick
   `mitm-ca-system-vX.Y.Z.zip` → **reboot**.
2. No metamodule required (the module bind-mounts directly; it does not
   rely on `system/` overlay mounting).

From a terminal with `adb` and a rooted device connected:

```sh
tools/install-device.sh -r            # push, install, reboot to activate
tools/install-device.sh -s SERIAL -r  # pick a device
```

## Adding your proxy's CA (any of three ways)

**A. Laptop helper (recommended for Burp's DER export):**
```sh
tools/add-cert.sh ~/Downloads/charles-proxy-ssl-cert.cer  # .pem/.crt/.cer/.der
tools/make-zip.sh   # rebuild the flashable zip, reinstall, reboot
```

**B. Entirely on-device:** copy the cert file(s) to `/sdcard/mitm-certs/`,
open the module in the KernelSU manager and tap **Action** — new certs
are hashed and staged automatically. Reboot to apply.

**C. Pre-hashed:** drop `<hash>.0` files straight into the module's
`certs/` (or `/sdcard/mitm-certs/`), reinstall/reboot.

## Per-tool CA export cheatsheet

| Tool | Export steps | Format note |
|------|--------------|-------------|
| Proxyman (macOS) | Certificate menu → Export → save `.pem` | PEM works as-is |
| Charles Proxy | Help → SSL Proxying → Save Charles Root Certificate | PEM works as-is |
| Burp Suite | Settings → Proxy → Import/Export CA certificate → **DER** | DER works as-is (auto-detected) |
| mitmproxy | `~/.mitmproxy/mitmproxy-ca-cert.pem` | PEM works as-is |
| Wireshark / tshark | No CA install needed for passive capture — set `SSLKEYLOGFILE` in the app instead (e.g. Chrome/Firefox) to decrypt | The module accepts cert files regardless; they just aren't used by passive capture |

Multi-certificate bundles resolve to the **first** certificate; prefer
single-cert files.

## Verify

After reboot, with a root shell:
```sh
su -c 'ls /apex/com.android.conscrypt/cacerts/ | wc -l'   # stock + your certs
su -c 'ls /system/etc/security/cacerts/ | wc -l'          # stock + your certs
su -c 'grep mitm-ca-system /data/adb/modules/mitm-ca-system/mitm-ca-system.log | tail -5'
```
The log should end with `bound and verified` (or
`service.sh: all stores healthy`) lines. Then point your proxy at the device
and confirm a TLS handshake for an intercepted host. The module log lives at
`/data/adb/modules/mitm-ca-system/mitm-ca-system.log`.

## Failure handling

`post-fs-data.sh` waits up to 20 s for a **non-empty** APEX store. If it
still is not populated, nothing is bound at all and the stock stores stay
visible — a zero-certificate trust store is never exposed.

`service.sh` runs at `late_start` and repeats up to 6 times (10 s apart)
until both stores verify. It does not trust a mount just because a mount
exists at the path: it compares the mount source, the file count and the
contents against the staged directory, removes its own stale bind if the
source was deleted, and rebuilds when the state file belongs to a previous
boot. Boots where both stores verified are logged with the kernel boot id.

Uninstalling the module unmounts its binds and removes the staging data
immediately; a reboot is still the clean way to return to stock TLS.

## Tests

`tests/run-host-tests.sh` exercises the real scripts in a private mount
namespace (needs `unshare`) and cross-checks `hash-cert.sh` against OpenSSL.
It covers the happy path, a re-run in the same boot, an APEX store that
activates late, a partially deleted staging dir, stale state from a previous
boot, colliding certificates, foreign mounts, uninstall, and a faithful
reproduction of the 2026-12-13 zero-certificate failure. It also checks the
flashable zip contents. 91 checks, no device needed.

## Uninstall

Remove the module in the KernelSU manager and reboot. Bind mounts vanish;
the stock certificate stores were never touched.

## Files

- `module.prop` – module metadata
- `common.sh` – shared paths, logging, mount/verification helpers
- `post-fs-data.sh` – pre-zygote merge + verified bind of both stores (blocking stage)
- `service.sh` – late_start safety net, re-applies binds if APEX was late
- `action.sh` – on-demand rescan of `/sdcard/mitm-certs`
- `hash-cert.sh` – on-device `<subject_hash_old>.0` computation and PEM
  normalization (PEM/DER; pure shell, no OpenSSL on the phone)
- `customize.sh` / `uninstall.sh` – install permissions / immediate cleanup
- `tools/add-cert.sh`, `tools/make-zip.sh`, `tools/install-device.sh` – laptop helpers
- `tests/run-host-tests.sh` – host regression suite (mount namespace)
- `certs/` – your staged CAs (gitignored; never commit real certs)

## License

MIT. Not affiliated with Proxyman, Charles, Burp Suite, Wireshark, or KernelSU.
