# AlwaysTrustUserCerts

A Magisk / KernelSU / APatch module that automatically copies user-installed CA certificates (`/data/misc/user/*/cacerts-added`) into the Android system trust store (`/system/etc/security/cacerts`) and the Android 14+ Conscrypt APEX trust store (`/apex/com.android.conscrypt/cacerts` and `/apex/com.android.conscrypt@*/cacerts`).

This enables HTTPS traffic interception (e.g., Burp Suite, mitmproxy, ProxyPin, Charles, Fiddler) on Android 7 through Android 17 without modifying apps or disabling SSL verification.

## What's New in v1.4.0

- **Unified `skip_mount` + single-source `tmpfs` architecture**: Never relies on Magic Mount / OverlayFS over `/system/etc/security/cacerts` or static `/apex/` directories, avoiding metamodule conflicts, `apexd-failed` boot errors on Android 17, and ZygiskNext/LSPosed namespace desync (`#43`, `#46`, `#49`, `#56`).
- **Android 15/16 soft bootloop fix (`#45`, `#55`)**: Relabels the `tmpfs` directory to `u:object_r:system_security_cacerts_file:s0` *before* copying certificates, verifies the live SELinux context under `Enforcing`, checks a minimum certificate count (`>= 10`) before replacing mounts, and enforces a 3-strike bootloop guard.
- **Consistent `/system` + `/apex` trust stores (`#47`, `#51`, `#52`)**: Binds the exact same verified `tmpfs` directory to `/system/etc/security/cacerts` and all active `/apex/com.android.conscrypt[/ @ver]/cacerts` mount points across PID 1, `zygote`, `zygote64`, `webview_zygote`, and `system_server` (deduplicated by mount namespace inode).
- **ColorOS / OxygenOS / RealmeUI / HyperOS / Samsung fixes (`#43`, `#48`, `#49`, `#51`)**:
  - Removed the `/system/bin/fold` dependency (missing on ColorOS/AOSP minimal toybox builds) by using `base64 -w 64` with an `awk` 64-column wrapper fallback for DER-to-PEM conversion.
  - Strict zygote detection (`PPid == 1 && Uid == 0`) so OEM app processes that rewrite `/proc/<pid>/cmdline` to `zygote64` are never misidentified.
  - Automatic stacked-`tmpfs` cleanup so repeated runs or stale mounts never pile up.
- **Live sync & post-FBE support**: `service.sh` watches `/data/misc/user/*/cacerts-added` via `inotifyd` (with polling fallback) and automatically re-syncs after File-Based Encryption (FBE) unlock or when you install/remove a user CA—no reboot required for newly added certs.
- **One-tap manual sync (`action.sh`)**: Trigger an immediate sync and status check directly from Magisk / KernelSU / APatch Manager.

## Installation

1. Install your proxy CA certificate as a **User** certificate in Android Settings (*Settings → Security & privacy → Encryption & credentials → Install a certificate → CA certificate*).
2. Download `AlwaysTrustUserCerts_v1.4.0.zip` from [Releases](https://github.com/1821746019/AlwaysTrustUserCerts/releases).
3. Flash the ZIP in Magisk, KernelSU, or APatch Manager.
   - **Important**: Disable or uninstall conflicting certificate modules (such as `MoveCertificate`) before rebooting (`#52`). `customize.sh` will warn you during installation if one is detected.
4. Reboot your device.
5. Verify under *Settings → Security & privacy → Encryption & credentials → Trusted credentials → System*.

## Known Platform Notes

### Firefox for Android (`#48`)
Firefox uses its own NSS certificate store and ignores Android system CAs by default. To trust system/user CAs in Firefox:
1. Open **Settings → About Firefox** and tap the Firefox logo 5 times to enable **Secret Settings**.
2. Go back to **Settings → Secret Settings** and enable **Use third party CA certificates**.

### KernelSU / KernelSU Next (`#46`)
If you enable **Unmount modules** for a target app in KernelSU, KernelSU may revert module-created mounts in that app's namespace. Disable **Unmount modules** for apps whose HTTPS traffic you intend to inspect.

### Android 17 (API 37) Certificate Transparency (`#56`)
On Android 17+, apps targeting `targetSdk >= 37` enforce **Certificate Transparency (CT)** for TLS certificates by default. Adding a custom CA to `/apex/com.android.conscrypt/cacerts` is still necessary, but leaf certificates signed by your proxy CA without valid Signed Certificate Timestamps (SCTs) will fail CT verification for `targetSdk >= 37` apps unless:
- Your interception proxy embeds SCTs from a local CT log and injects the log list into `/data/misc/keychain/ct/{v1,v2,v3}` (see [HTTP Toolkit's Android 17 CT guide](https://httptoolkit.com/blog/android-17-certificate-transparency/)), or
- You bypass CT checks for the target app.

## CLI & Debugging

You can inspect or trigger certificate synchronization manually via ADB:

```sh
# Print current trust store, mount, SELinux, and watcher status
su -c 'sh /data/adb/modules/trustusercerts/service.sh --status'

# Force an immediate full injection
su -c 'sh /data/adb/modules/trustusercerts/service.sh --inject'

# View logs
su -c 'cat /data/adb/trustusercerts/trustusercerts.log'
```

## Building & Testing

```sh
# Run unit tests
sh tests/run.sh

# Build release ZIP + SHA-256 checksum
python3 scripts/package.py --output-dir dist
```

## Credits

Originally created by [Jeroen Beckers (NVISO)](https://github.com/NVISOsecurity/AlwaysTrustUserCerts). Maintained and modernized in this fork with community fixes for Android 14–17.
