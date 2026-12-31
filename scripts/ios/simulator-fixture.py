#!/usr/bin/env python3
"""Print the newest installed iOS runtime that supports a device, and the device type.

A new Xcode can install a runtime that no longer supports the fixture device.
Usage: simulator-fixture.py "iPhone 14 Pro"
"""
import json
import subprocess
import sys

name = sys.argv[1]
pinned_runtime, pinned_type = (sys.argv[2:] + ["", ""])[:2]
if pinned_runtime and pinned_type:
    print(pinned_runtime, pinned_type)
    sys.exit()
listed = subprocess.run(["xcrun", "simctl", "list", "runtimes", "available", "--json"],
                        check=True, capture_output=True, text=True).stdout
runtimes = [r for r in json.loads(listed)["runtimes"] if r["name"].startswith("iOS")]
for runtime in sorted(runtimes, key=lambda r: tuple(map(int, r["version"].split("."))), reverse=True):
    if pinned_runtime and runtime["identifier"] != pinned_runtime:
        continue
    for device in runtime.get("supportedDeviceTypes", []):
        if (device["identifier"] == pinned_type if pinned_type else device["name"] == name):
            print(runtime["identifier"], device["identifier"])
            sys.exit()
sys.exit(f"No compatible iOS simulator for {pinned_type or name} on {pinned_runtime or 'any installed runtime'}")
