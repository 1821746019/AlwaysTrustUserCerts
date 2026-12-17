#!/usr/bin/env python3
"""Deterministic Magisk/KernelSU/APatch module packager for AlwaysTrustUserCerts."""

from __future__ import annotations

import argparse
import hashlib
import pathlib
import re
import sys
import zipfile

FIXED_ZIP_TIME = (2026, 1, 1, 0, 0, 0)

INCLUDE_FILES = [
    "META-INF/com/google/android/update-binary",
    "META-INF/com/google/android/updater-script",
    "module.prop",
    "skip_mount",
    "customize.sh",
    "post-fs-data.sh",
    "service.sh",
    "action.sh",
    "uninstall.sh",
    "sh/common.sh",
]

EXECUTABLE_FILES = {
    "META-INF/com/google/android/update-binary",
    "customize.sh",
    "post-fs-data.sh",
    "service.sh",
    "action.sh",
    "uninstall.sh",
    "sh/common.sh",
}

TEXT_LF_FILES = set(INCLUDE_FILES) - {"skip_mount"}


def parse_module_prop(path: pathlib.Path) -> dict[str, str]:
    props: dict[str, str] = {}
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        props[k.strip()] = v.strip()
    return props


def build_zip(repo_dir: pathlib.Path, out_dir: pathlib.Path) -> tuple[pathlib.Path, pathlib.Path]:
    prop_path = repo_dir / "module.prop"
    props = parse_module_prop(prop_path)
    for key in ("id", "name", "version", "versionCode", "author", "description"):
        if not props.get(key):
            raise ValueError(f"module.prop missing required field: {key}")

    version = props["version"]
    if not re.match(r"^v?[0-9]+\.[0-9]+(\.[0-9]+)?([.-][A-Za-z0-9]+)?$", version):
        raise ValueError(f"Invalid version in module.prop: {version!r}")

    out_dir.mkdir(parents=True, exist_ok=True)
    zip_name = f"AlwaysTrustUserCerts_{version}.zip"
    zip_path = out_dir / zip_name
    sha_path = out_dir / f"{zip_name}.sha256"

    with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
        for rel in sorted(INCLUDE_FILES):
            src = repo_dir / rel
            if not src.is_file():
                raise FileNotFoundError(f"Required module file missing: {rel}")
            data = src.read_bytes()
            if rel in TEXT_LF_FILES:
                data = data.replace(b"\r\n", b"\n").replace(b"\r", b"\n")

            zi = zipfile.ZipInfo(filename=rel, date_time=FIXED_ZIP_TIME)
            zi.compress_type = zipfile.ZIP_DEFLATED
            zi.create_system = 3  # Unix
            mode = 0o100755 if rel in EXECUTABLE_FILES else 0o100644
            zi.external_attr = mode << 16
            zf.writestr(zi, data)

    # Self-verify archive
    with zipfile.ZipFile(zip_path, "r") as zf:
        bad = zf.testzip()
        if bad is not None:
            raise RuntimeError(f"Corrupted ZIP entry: {bad}")
        names = zf.namelist()
        for forbidden_prefix in ("apex/", "system/etc/security/cacerts/"):
            if any(n.startswith(forbidden_prefix) for n in names):
                raise RuntimeError(f"Forbidden static directory in ZIP: {forbidden_prefix}")
        for rel in INCLUDE_FILES:
            if rel not in names:
                raise RuntimeError(f"Missing entry in ZIP: {rel}")
            info = zf.getinfo(rel)
            mode = (info.external_attr >> 16) & 0o777
            expected_mode = 0o755 if rel in EXECUTABLE_FILES else 0o644
            if mode != expected_mode:
                raise RuntimeError(f"Wrong mode for {rel}: {oct(mode)} != {oct(expected_mode)}")
            if rel in TEXT_LF_FILES and b"\r" in zf.read(rel):
                raise RuntimeError(f"CR byte found in {rel}")

    digest = hashlib.sha256(zip_path.read_bytes()).hexdigest()
    sha_path.write_text(f"{digest}  {zip_name}\n", encoding="utf-8", newline="\n")

    print(f"Built: {zip_path} ({zip_path.stat().st_size} bytes)")
    print(f"SHA256: {digest}")
    return zip_path, sha_path


def main() -> int:
    parser = argparse.ArgumentParser(description="Package AlwaysTrustUserCerts Magisk/KSU/APatch module.")
    parser.add_argument("--repo-dir", type=pathlib.Path, default=pathlib.Path(__file__).resolve().parent.parent)
    parser.add_argument("--output-dir", type=pathlib.Path, default=pathlib.Path("dist"))
    args = parser.parse_args()
    build_zip(args.repo_dir.resolve(), args.output_dir.resolve())
    return 0


if __name__ == "__main__":
    sys.exit(main())
