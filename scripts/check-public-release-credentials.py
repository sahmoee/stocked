#!/usr/bin/env python3
"""Refuse App Store archives carrying the private Worker app key or provider credentials."""
import argparse
from pathlib import Path
import plistlib
import re


def populated(value):
    return isinstance(value, str) and bool(value.strip()) and not re.fullmatch(r"\$\([A-Z_0-9]+\)", value.strip())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    archive = parser.parse_args().archive
    apps = list((archive / "Products" / "Applications").glob("*.app"))
    if len(apps) != 1:
        parser.error("Expected exactly one archived app")
    app = apps[0]
    roots = [app / "Info.plist", *sorted(app.glob("**/*.appex/Info.plist")),
             *sorted(app.glob("**/Watch/*.app/Info.plist"))]
    deny = {
        "stockedworkerkey", "stockedsharedkey", "stockedcataloguepublishtoken",
        "openaikey", "openaiapikey", "openaiapisecret", "anthropickey", "anthropicapikey",
        "claudeapikey", "codexapikey", "codextoken", "aiworkerkey",
    }
    blocked = []
    count = 0
    for path in roots:
        with path.open("rb") as file:
            plist = plistlib.load(file)
        if path == roots[0] and plist.get("CFBundleIdentifier") != "com.sowens.Stocked":
            parser.error("Not the Stocked iOS application")
        if path == roots[0] and plist.get("StockedHouseholdMobileV2") != "1":
            blocked.append("Keyless household v2 must be enabled for the public app")
        for key, value in plist.items():
            compact = re.sub(r"[^a-z0-9]", "", key.lower())
            if compact in deny and populated(value):
                blocked.append(f"{path.parent.name}: forbidden configured key {key}")
        count += 1
    if blocked:
        parser.exit(1, "\n".join(blocked) + "\n")
    print(f"Stocked public archive configuration passed ({count} manifests; no credential values printed)")


if __name__ == "__main__":
    main()
