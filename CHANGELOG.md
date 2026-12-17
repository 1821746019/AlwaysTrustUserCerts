## v1.4.1

* Fixed boot-time `/apex/com.android.conscrypt/cacerts` namespace race: bind root namespace and `init`/`zygote`/`zygote64` *before* scanning child PIDs (eliminating the multi-second window where early auto-start apps could inherit an unmounted `/apex` namespace), and run a post-mount catch-up sweep across `ns_target_pids` to catch any stragglers forked mid-injection
* Added `reconcile_missing_apex_mounts` on `--sync` / Action so tapping the module Action immediately heals any existing process missing `/apex` tmpfs without rebooting or force-stopping apps
* Fixed `inotifyd` Live Sync watcher failing to watch newly created `cacerts-added/` directories (e.g., first-ever user cert installed after boot or new work/clone profile): automatically re-arms `inotifyd` whenever the watched directory set changes
* Updated `sync_live_store` to refresh module stats after in-place live certificate updates

## v1.4.0

* Unified `skip_mount` + single-source `tmpfs` architecture supporting Android 7 through Android 17 (Magisk, Kitsune, KernelSU, KernelSU Next, APatch)
* Fixed Android 15/16 soft bootloop (`#45`, `#55`): relabel `tmpfs` mount directory to `u:object_r:system_security_cacerts_file:s0` *before* populating certificates, verify non-`tmpfs` SELinux context under Enforcing, enforce minimum cert count guard, and add 3-strike bootloop protection
* Fixed `/apex/com.android.conscrypt` vs `/system/etc/security/cacerts` desync (`#47`, `#51`, `#52`): bind the exact same verified `tmpfs` to both `/system/etc/security/cacerts` and all active `/apex/com.android.conscrypt` / `@<version>` paths
* Fixed ColorOS / OxygenOS / RealmeUI / HyperOS failures (`#43`, `#48`, `#49`): removed `fold` dependency (uses `base64 -w 64` with `awk` fallback), strict `PPid==1 && Uid==0` zygote detection to ignore OEM app processes spoofed as `zygote64`, safe glob/symlink handling, and namespace-deduplicated `nsenter` injection
* Fixed ZygiskNext / LSPosed / KernelSU Next mount isolation (`#46`): decoupled certificate store from module Magic Mount directory and added periodic zygote mount reconciliation in `service.sh`
* Added Android 17 (API 37) forward compatibility (`#56`): zero static `apex/` directories in ZIP (avoids `apexd-failed`), dynamic `@<version>` APEX discovery, and documentation for Android 17 mandatory Certificate Transparency (CT)
* Added real-time `inotifyd` + polling certificate watcher in `service.sh`, manual sync via `action.sh`, conflict detection in `customize.sh` (e.g., `MoveCertificate`), and clean state cleanup in `uninstall.sh`
* Added automated CI testing (`shellcheck`, unit test suite) and deterministic GitHub Release packaging

## v1.3

* Fixed bug on A14
* Fixed bug on A15/A16

## v1.2

* Added automatic update support

## v1.1

* Fixed permission issue for non-conscrypt
* Fixed removal of certs for non-conscrypt
* Renamed repo

## v1.0

* Add support for mainline/conscrypt certificates
* Add support for multiple users
* Add support for KernelSU

## v0.4.1

* Supports Android 10
* Updated Module to be compatible with latest Magisk module template (v20.4+)

## v0.3

* The module now removes all user-installed certificates from the system store before copying them over, so that user certificates that were removed will no longer be kept in the system store.

## v0.2

* Fixed directory creation bug
* Updated Module to be compatible with latest Magisk module template (v15+)

## v0.1

* Initial release
