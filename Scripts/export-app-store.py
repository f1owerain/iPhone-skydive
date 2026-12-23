#!/usr/bin/env python3
"""Add the matching WebRTC symbols to an iOS archive, then export it with Xcode."""

import argparse
import errno
import json
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[1]
SYMBOL_BUNDLE = "WebRTC.framework.dSYM"
IOS_ASSET_BUNDLE = "WebRTC-ios-arm64.dSYM"


def uuids(binary):
    output = subprocess.check_output(["xcrun", "dwarfdump", "--uuid", binary], text=True)
    return set(re.findall(r"^UUID: ([\w-]+) \(([^)]+)\)", output, re.MULTILINE))


def require_matching_symbols(bundle, expected):
    dwarf = bundle / "Contents/Resources/DWARF/WebRTC"
    if not dwarf.is_file() or not expected.issubset(uuids(dwarf)):
        raise SystemExit(f"WebRTC symbols at {bundle} do not match the archived framework.")


def install_bundle(staged, destination, expected):
    # Publish only complete bundles, including when two exports share a cache.
    try:
        staged.rename(destination)
    except OSError as error:
        if error.errno not in (errno.EEXIST, errno.ENOTEMPTY):
            raise
    require_matching_symbols(destination, expected)


def fetch_symbols(cache, version, expected):
    major = version.split(".")[0]
    url = f"https://github.com/stasel/WebRTC/releases/download/{version}/WebRTC-M{major}-dSYM.zip"
    cache.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=cache.parent) as temp:
        staging = Path(temp)
        zip_file = staging / "symbols.zip"
        subprocess.run(["curl", "--fail", "--location", "--retry", "3", "--output", zip_file, url],
                       check=True)
        subprocess.run(["unzip", "-q", zip_file, f"{IOS_ASSET_BUNDLE}/*", "-d", staging],
                       check=True)
        bundle = staging / IOS_ASSET_BUNDLE
        require_matching_symbols(bundle, expected)
        install_bundle(bundle, cache, expected)


def add_symbols(archive):
    with (archive / "Info.plist").open("rb") as file:
        app_path = plistlib.load(file)["ApplicationProperties"]["ApplicationPath"]
    framework = archive / "Products" / app_path / "Frameworks/WebRTC.framework/WebRTC"
    expected = uuids(framework)
    if not expected:
        raise SystemExit(f"No WebRTC UUID found in {framework}.")

    destination = archive / "dSYMs" / SYMBOL_BUNDLE
    if not destination.exists():
        project = subprocess.check_output(
            ["xcodegen", "dump", "--spec", ROOT / "project.yml", "--type", "json", "--no-env"],
            text=True,
        )
        version = json.loads(project)["packages"]["WebRTC"]["exactVersion"]
        cache = Path.home() / "Library/Caches/SkyPhone/WebRTC" / version / SYMBOL_BUNDLE
        if not cache.exists():
            fetch_symbols(cache, version, expected)
        require_matching_symbols(cache, expected)

        destination.parent.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir=destination.parent) as temp:
            bundle = Path(temp) / SYMBOL_BUNDLE
            shutil.copytree(cache, bundle)
            install_bundle(bundle, destination, expected)

    require_matching_symbols(destination, expected)
    print(f"Verified WebRTC symbols in {destination}", flush=True)


def verify_encryption_declaration(archive):
    (info,) = (archive / "Products/Applications").glob("*.app/Info.plist")
    with info.open("rb") as file:
        declaration = plistlib.load(file).get("ITSAppUsesNonExemptEncryption")
    if type(declaration) is not bool:
        raise ValueError("Missing or invalid encryption declaration in the archived app. Review export compliance before upload.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path, help="new iOS .xcarchive")
    parser.add_argument("export_options", type=Path, help="Xcode export options plist")
    parser.add_argument("export_path", type=Path, help="Xcode export output path")
    parser.add_argument("--allow-provisioning-updates", action="store_true")
    args = parser.parse_args()

    with args.export_options.open("rb") as file:
        options = plistlib.load(file)
    if options.get("uploadSymbols") is not True:
        parser.error("set uploadSymbols to true in the export options plist")
    verify_encryption_declaration(args.archive)
    add_symbols(args.archive)
    command = [
        "xcodebuild", "-exportArchive",
        "-archivePath", args.archive,
        "-exportOptionsPlist", args.export_options,
        "-exportPath", args.export_path,
    ]
    if args.allow_provisioning_updates:
        command.append("-allowProvisioningUpdates")
    return subprocess.run(command).returncode


if __name__ == "__main__":
    raise SystemExit(main())
