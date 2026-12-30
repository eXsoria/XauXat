#!/usr/bin/env python3
"""Print the newest installed iOS runtime that supports a device, and the device type.

A new Xcode can install a runtime that no longer supports the fixture device.
Usage: simulator-fixture.py "iPhone 14 Pro"
"""
import json
import subprocess
import sys

name = sys.argv[1]
listed = subprocess.run(["xcrun", "simctl", "list", "runtimes", "available", "--json"],
                        check=True, capture_output=True, text=True).stdout
runtimes = [r for r in json.loads(listed)["runtimes"] if r["name"].startswith("iOS")]
for runtime in sorted(runtimes, key=lambda r: tuple(map(int, r["version"].split("."))), reverse=True):
    for device in runtime.get("supportedDeviceTypes", []):
        if device["name"] == name:
            print(runtime["identifier"], device["identifier"])
            sys.exit()
sys.exit(f"No installed iOS runtime supports the {name} test fixture")
