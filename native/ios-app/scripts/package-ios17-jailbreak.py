#!/usr/bin/env python3
"""Sign and package the opt-in iOS 17 app; never modifies the original build."""
from pathlib import Path
import argparse
import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[3]
COMPAT = ROOT / "native/ios-app/compat"
BUNDLE = "nz.zheha.poki.ios17"
PACKAGE = "nz.zheha.poki.ios17"


def run(*args, **kwargs):
    return subprocess.run(list(map(str, args)), check=True, **kwargs)


def plist(path):
    return plistlib.loads(path.read_bytes())


def executable(bundle):
    return bundle / plist(bundle / "Info.plist")["CFBundleExecutable"]


def verify(app):
    info = plist(app / "Info.plist")
    assert info.get("CFBundleIdentifier") == BUNDLE, "Not the separate compatibility app"
    assert info.get("PokiJailbreakBuild") is True, "Jailbreak compile marker missing"
    assert info.get("PokiAutomationBackend") == "icli-1.0.0"
    assert tuple(map(int, info["MinimumOSVersion"].split("."))) <= (17, 1, 1)
    assert {p.name for p in (app / "PlugIns").glob("*.appex")} == {"PokiWidgets.appex"}
    binaries = {executable(app), *(app.rglob("*.dylib"))}
    for bundle in [*app.rglob("*.framework"), *app.rglob("*.appex")]:
        if (bundle / "Info.plist").is_file():
            binaries.add(executable(bundle))
    for binary in sorted(binaries):
        output = run("xcrun", "vtool", "-show-build", binary, stdout=subprocess.PIPE, text=True).stdout
        minimums = re.findall(r"\bminos\s+(\d+(?:\.\d+)*)", output)
        assert minimums, f"No Mach-O deployment version: {binary.name}"
        assert all(tuple(map(int, v.split("."))) <= (17, 1, 1) for v in minimums), f"Newer OS binary: {binary.name}: {minimums}"
    return info, binaries


def sign(app, binaries):
    main = executable(app)
    for binary in sorted(binaries - {main}):
        if binary.parent.suffix == ".appex":
            entitlements = {
                "application-identifier": BUNDLE + ".widgets",
                "com.apple.security.application-groups": ["group." + BUNDLE],
            }
            with tempfile.NamedTemporaryFile(suffix=".plist") as f:
                f.write(plistlib.dumps(entitlements)); f.flush()
                run("ldid", "-S" + f.name, "-Cadhoc", binary)
        else:
            run("ldid", "-S", "-Cadhoc", binary)
    profile = COMPAT / "PokiJailbreak.entitlements"
    run("ldid", "-S" + str(profile), "-Cadhoc", main)
    signed = run("ldid", "-e", main, stdout=subprocess.PIPE).stdout
    assert plistlib.loads(signed) == plist(profile), "Signed entitlements differ"


def zip_app(app, output):
    with zipfile.ZipFile(output, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as archive:
        for path in sorted(app.rglob("*")):
            if path.is_symlink():
                raise RuntimeError("Unexpected symlink in iOS app bundle")
            if path.is_file():
                archive.write(path, Path("Payload/Poki.app") / path.relative_to(app))
    with zipfile.ZipFile(output) as archive:
        assert plistlib.loads(archive.read("Payload/Poki.app/Info.plist"))["CFBundleIdentifier"] == BUNDLE


def deb(app, output, version, flavor):
    prefix, arch = {"rootless": ("var/jb/", "iphoneos-arm64"), "roothide": ("", "iphoneos-arm64e")}[flavor]
    with tempfile.TemporaryDirectory(prefix="poki-ios17-deb-") as tmp:
        stage = Path(tmp)
        installed = stage / prefix / "Applications/PokiIOS17.app"
        installed.parent.mkdir(parents=True)
        shutil.copytree(app, installed)
        control = stage / "DEBIAN"
        control.mkdir()
        (control / "control").write_text(
            f"Package: {PACKAGE}\nName: Poki iOS 17\nVersion: {version}\nArchitecture: {arch}\n"
            "Maintainer: honanq\nSection: Utilities\nDepends: firmware (>= 17.0), uikittools\n"
            "Description: Jailbreak-only Poki compatibility build using Apelin's IcliKit backend.\n")
        app_path = "/" + prefix + "Applications/PokiIOS17.app"
        (control / "postinst").write_text(f'#!/bin/sh\nset -eu\nif [ "$1" = configure ]; then\n    uicache -p "{app_path}"\nfi\n')
        (control / "prerm").write_text(f'#!/bin/sh\nset -eu\ncase "$1" in remove|deconfigure) uicache -u "{app_path}" ;; esac\n')
        for name in ("postinst", "prerm"):
            (control / name).chmod(0o755)
        run("dpkg-deb", "--root-owner-group", "-Zxz", "--build", stage, output)
        reported = run("dpkg-deb", "--field", output, "Architecture", stdout=subprocess.PIPE, text=True).stdout.strip()
        assert reported == arch


def main():
    parser = argparse.ArgumentParser(__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("out", type=Path)
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="poki-ios17-ipa-") as temp:
        app = Path(temp) / "Poki.app"
        shutil.copytree(args.app, app)
        info, binaries = verify(app)
        sign(app, binaries)
        version = info["CFBundleShortVersionString"]
        build = info["CFBundleVersion"]
        sha = os.environ.get("GITHUB_SHA", "local")[:7]
        base = f"Poki_{version}_ios17_{sha}"
        zip_app(app, args.out / (base + ".ipa"))
        for flavor in ("rootless", "roothide"):
            deb(app, args.out / (base + "_" + flavor + ".deb"), f"{version}+ios17.{build}", flavor)
    artifacts = [*args.out.glob("*.ipa"), *args.out.glob("*.deb")]
    (args.out / "SHA256SUMS").write_text("".join(f"{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.name}\n" for p in sorted(artifacts)))
    manifest = {"commit": os.environ.get("GITHUB_SHA", "local"), "version": version,
                "build": build, "minimumOS": info["MinimumOSVersion"], "bundleID": BUNDLE,
                "backend": "IcliKit 1.0.0", "deviceTested": False,
                "requires": "Active compatible jailbreak; private entitlements must be retained"}
    (args.out / "BUILD-INFO.json").write_text(json.dumps(manifest, indent=2) + "\n")
    print((args.out / "SHA256SUMS").read_text())


if __name__ == "__main__":
    main()
