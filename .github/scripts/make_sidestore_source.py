#!/usr/bin/env python3
"""Write source.json (AltStore/SideStore app source) for the public StashApp-builds repo.

Usage: make_sidestore_source.py <App.app dir> <ipa file> <base url> <out dir> <release notes>
Reads bundle id, version, build, minimum iOS and privacy strings from the built app's Info.plist.
"""
import datetime
import json
import os
import plistlib
import sys

app_dir, ipa, base, out_dir, notes = sys.argv[1:6]
base = base.rstrip('/') + '/'
with open(os.path.join(app_dir, 'Info.plist'), 'rb') as f:
    info = plistlib.load(f)

bundle_id = info['CFBundleIdentifier']
version = info.get('CFBundleShortVersionString', '1.0')
build = str(info.get('CFBundleVersion', '1'))
min_os = info.get('MinimumOSVersion', '17.0')
privacy = {k: v for k, v in info.items() if k.startswith('NS') and k.endswith('UsageDescription')}
ipa_name = os.path.basename(ipa)
size = os.path.getsize(ipa)
date = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0).isoformat()
icon = base + 'icon.png'
download = base + ipa_name
tint = "#7C5CFF"
description = "A client for a self-hosted Stash media server: browse and play your library on iPhone and iPad."

source = {
    "name": "StashApp builds",
    "identifier": "io.github.fettucciny.stashapp-builds",
    "subtitle": "Personal StashApp builds",
    "description": description,
    "iconURL": icon,
    "website": "https://github.com/Fettucciny/StashApp-builds",
    "tintColor": tint,
    "apps": [{
        "name": "Stash",
        "bundleIdentifier": bundle_id,
        "developerName": "Fettucciny",
        "subtitle": "Stash client",
        "localizedDescription": description,
        "iconURL": icon,
        "tintColor": tint,
        "category": "entertainment",
        "screenshots": [],
        "versions": [{
            "version": version,
            "buildVersion": build,
            "date": date,
            "localizedDescription": notes,
            "downloadURL": download,
            "size": size,
            "minOSVersion": min_os,
        }],
        # legacy (AltStore 1.x style) fields, read by older SideStore versions
        "version": version,
        "versionDate": date,
        "versionDescription": notes,
        "downloadURL": download,
        "size": size,
        "appPermissions": {"entitlements": [], "privacy": privacy},
    }],
    "news": [],
}

with open(os.path.join(out_dir, 'source.json'), 'w', encoding='utf-8') as f:
    json.dump(source, f, ensure_ascii=False, indent=2)
print(f"source.json: {bundle_id} {version} ({build}) {size} bytes -> {download}")
