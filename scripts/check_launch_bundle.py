#!/usr/bin/env python3
"""Validate the common iOS/macOS app/extension packaging contract."""
import argparse
import plistlib
import re
import subprocess
from pathlib import Path


def contents(bundle):
    return bundle / "Contents" if (bundle / "Contents").is_dir() else bundle


def assert_no_quarantine(bundle):
    result = subprocess.run(
        ["/usr/bin/xattr", "-lr", str(bundle)],
        check=True,
        capture_output=True,
    )
    quarantined = [
        line.split(b": com.apple.quarantine:", 1)[0].decode(errors="replace")
        for line in result.stdout.splitlines()
        if b": com.apple.quarantine:" in line
    ]
    assert not quarantined, (
        "Bundle contains com.apple.quarantine extended attributes: "
        + ", ".join(quarantined)
    )


def validate(bundle):
    assert_no_quarantine(bundle)
    root = contents(bundle)
    info = plistlib.loads((root / "Info.plist").read_bytes())
    identifier = info["CFBundleIdentifier"]
    versions = (info["CFBundleShortVersionString"], info["CFBundleVersion"])
    schemes = {scheme for item in info.get("CFBundleURLTypes", [])
               for scheme in item.get("CFBundleURLSchemes", [])}
    assert "newsapp" in schemes, "Missing newsapp URL registration"
    resources = root / "Resources" if root.name == "Contents" else root
    assert (resources / "Metadata.appintents").is_dir(), "Missing Shortcuts metadata"
    assert (resources / "PrivacyInfo.xcprivacy").is_file(), "Missing privacy manifest"
    strings_path = resources / "Localizable.strings"
    assert strings_path.is_file(), "Missing alert localization strings"
    strings_data = strings_path.read_bytes()
    if strings_data.startswith(b"bplist00"):
        localizations = plistlib.loads(strings_data)
        for key in ("TOPIC_ALERT_TITLE", "TOPIC_ALERT_BODY"):
            assert localizations.get(key) == "%@", f"Missing or invalid {key} localization"
    else:
        # Xcode may compile .strings resources to UTF-16, while hand-assembled
        # bundles retain the UTF-8 source file.
        encoding = "utf-16" if strings_data.startswith((b"\xff\xfe", b"\xfe\xff")) else "utf-8"
        strings = strings_data.decode(encoding)
        for key in ("TOPIC_ALERT_TITLE", "TOPIC_ALERT_BODY"):
            pattern = rf'^\s*"{key}"\s*=\s*"%@"\s*;\s*$'
            assert re.search(pattern, strings, re.MULTILINE), f"Missing or invalid {key} localization"
    extensions = sorted((root / "PlugIns").glob("*.appex"))
    assert len(extensions) == 2, f"Expected widget and share extensions, found {len(extensions)}"
    points = set()
    for extension in extensions:
        data = plistlib.loads((contents(extension) / "Info.plist").read_bytes())
        assert data["CFBundleIdentifier"].startswith(identifier + "."), f"Wrong extension identity: {extension.name}"
        actual = (data["CFBundleShortVersionString"], data["CFBundleVersion"])
        assert actual == versions, f"Version mismatch: {extension.name}: {actual} != {versions}"
        points.add(data["NSExtension"]["NSExtensionPointIdentifier"])
    assert "com.apple.widgetkit-extension" in points, "Missing widget extension"
    assert "com.apple.share-services" in points, "Missing share extension"
    print(f"PASS {bundle.name}: version {versions[0]} ({versions[1]}), widgets, sharing, URLs, Shortcuts, privacy")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundles", nargs="+", type=Path)
    for bundle in parser.parse_args().bundles:
        validate(bundle)
