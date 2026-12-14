# MITM CA System Trust (KernelSU module)

Trust your interception proxy's CA certificate system-wide on a rooted
Android device — for Proxyman, Charles Proxy, Burp Suite, mitmproxy, and
friends. No app modifications. On KernelSU, the apps you intercept must not
have "Umount modules" set in their App Profile (see
[Apps still reject the CA](#apps-still-reject-the-ca)).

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
The merged stores are staged under `/data/adb/mitm-ca-system` (root-only;
v1.0.0/v1.1.0 used `/data/local/tmp`, which the adb shell user can modify,
and that legacy location is cleaned up automatically).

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
3. Updating over an existing install keeps every CA that was staged on the
   device through the Action button (`customize.sh` carries them over;
   `tools/install-device.sh` does the same).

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
This personal zip **contains your CA** — install it only on your own
devices and never publish it. Public releases are built with
`tools/make-zip.sh --release`, which packages only the committed tree and
refuses to build if a CA certificate would end up inside.

**B. Entirely on-device:** copy the cert file(s) to `/sdcard/mitm-certs/`,
open the module in the KernelSU manager and tap **Action** — new certs
are hashed and staged automatically. Reboot to apply. Every file is
parsed, including `.0` files: a misnamed `.0` is staged under its real
hash, and a file that is not a certificate is refused.

**C. Pre-hashed:** drop `<hash>.0` files straight into the module's
`certs/` on the laptop, rebuild with `tools/make-zip.sh`, reinstall and
reboot. These are not checked on the device, so the name must be the
`openssl x509 -subject_hash_old` value (use path A when unsure).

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
and confirm a TLS handshake for an intercepted host **from an app**: a root
shell and an app can see different mounts. To check what apps inherit,
read the store through zygote's mount namespace:
```sh
su -c 'ls /proc/$(pidof zygote64)/root/apex/com.android.conscrypt/cacerts | wc -l'
```
Zygote's view does not include what KernelSU hides from a given app; see
[Apps still reject the CA](#apps-still-reject-the-ca).
The module log lives at
`/data/adb/modules/mitm-ca-system/mitm-ca-system.log` and is trimmed to its
last 400 lines once it passes 64 KiB.

## Apps still reject the CA

KernelSU unmounts module mounts for apps whose App Profile has **Umount
modules** enabled, which is the default for every app without root. With
susfs the mounts may still be listed in the app's `/proc/self/mountinfo`,
but its path lookups reach the stock store. Such an app sees only the stock
certificates and fails with `Trust anchor for certification path not
found`, even though root, the adb shell and zygote all see the merged
store.

Turn **Umount modules** off for each app you want to intercept: in the
KernelSU manager open Superuser, pick the app, choose a custom profile and
disable Umount modules, then force-stop the app. The app does not need
root. From a root shell the same setting is:

```sh
ksud profile get com.example.app > /data/local/tmp/p.json   # note the uid
# set "use_default": false and "umount_modules": false, then
ksud profile set /data/local/tmp/p.json
```

Only the apps you change see module mounts again; root hiding stays in
place for every other app. Tested on KernelSU Next with susfs v2.4.0: with
the default profile a test app saw 120 APEX certificates and rejected both
the mitmproxy and the ProxyPin CA; with Umount modules off it saw 122 and
completed HTTPS requests through both proxies. Turning off susfs's
`hide_sus_mnts_for_non_su_procs` alone did not help.

## Failure handling

KernelSU blocks boot for at most 10 s while `post-fs-data.sh` runs, and
only binds made before zygote starts are inherited by apps. The script
therefore waits at most 6 s for a **non-empty** APEX store. If it still is
not populated, nothing is bound at all and the stock stores stay visible:
a zero-certificate trust store is never exposed.

`service.sh` runs at `late_start` and repeats up to 6 times (10 s apart)
until both stores verify. It does not trust a mount just because a mount
exists at the path: it compares the mount source (device and path), the
file count and the contents against the staged directory, removes its own
stale bind if the source was deleted, and rebuilds when the state file
belongs to a previous boot. If only the system store failed, only that
store is rebuilt. It never deletes staging that is still the source of a
mounted bind. Every run logs the kernel boot id.

`service.sh` runs after zygote has started, so its repairs are seen by
root and the adb shell but may not reach apps until the next reboot. On the
test device a change to the APEX bind made after zygote started never
reached zygote (the system store bind did). Whenever `service.sh` changes a
bind it compares zygote's view of both stores with its own and logs a
`WARN: zygote … sees …` line if they differ; when you see one, reboot.

## Tests

`tests/run-host-tests.sh` runs everything, no device needed (142 checks).
It needs `unshare` with user namespaces, `openssl`, `zip`/`unzip` and
`git`; `busybox` is used when installed.

- Store scenarios (89 checks): the real `post-fs-data.sh`, `service.sh`
  and `uninstall.sh` in a private mount namespace. Happy path, re-run in the
  same boot, certs removed while bound, a faithful reproduction of the
  2026-12-13 zero-certificate failure, late APEX, truncated staging, stale
  state, foreign mounts, collisions, uninstall, upgrade from a v1.1.0
  bind, system-only rebuild, the zygote-view check, log trimming, umask 0
  (as KernelSU runs scripts), BusyBox.
- `tests/hash-cert-tests.sh` (10): `hash-cert.sh` against OpenSSL,
  including byte-identical PEM output.
- `tests/action-tests.sh` (22): Action staging of PEM/DER/`.0` files and
  certificate carry-over on update.
- `tests/package-tests.sh` (21): zip layout and the `--release` guards.

## Uninstall

Remove the module in the KernelSU manager and reboot. KernelSU removes the
module at that boot and runs `uninstall.sh`, which deletes the staging
data; the binds are gone because the module no longer runs. The stock
certificate stores were never touched. To restore stock trust without a
reboot, run `su -c sh /data/adb/modules/mitm-ca-system/uninstall.sh`.

## Files

- `module.prop` – module metadata
- `common.sh` – shared paths, logging, mount/verification helpers
- `post-fs-data.sh` – pre-zygote merge + verified bind of both stores (blocking stage)
- `service.sh` – late_start safety net: verifies, repairs or rebuilds the
  binds and checks zygote's view
- `action.sh` – on-demand rescan of `/sdcard/mitm-certs`
- `hash-cert.sh` – on-device `<subject_hash_old>.0` computation and PEM
  normalization (PEM/DER; pure shell, no OpenSSL on the phone)
- `customize.sh` – install permissions; keeps device-staged CAs on update
- `uninstall.sh` – unmounts our binds and removes staging (run by KernelSU on removal)
- `tools/add-cert.sh`, `tools/make-zip.sh`, `tools/install-device.sh` – laptop helpers
- `tests/run-host-tests.sh` – host regression suite; runs
  `tests/hash-cert-tests.sh`, `tests/action-tests.sh` and
  `tests/package-tests.sh` too
- `certs/` – your staged CAs (gitignored; never commit real certs)

## License

MIT. Not affiliated with Proxyman, Charles, Burp Suite, Wireshark, or KernelSU.
