#!/usr/bin/env python3
"""Offline check of the checked-in XauXat iOS catalogs, no access to user data."""

import argparse
import json
import re
from pathlib import Path

IOS = Path(__file__).resolve().parents[2] / "apps" / "ios"
ENTRY = re.compile(r'^("(?:[^"\\]|\\.)*")\s*=\s*("(?:[^"\\]|\\.)*");$')
FORMAT = re.compile(r'%(?:[1-9]\d*\$)?(?:l{1,2}|z)?[@diufs]')
# Swift interpolations generally require type information from Xcode. These
# notification values in XauXatHomeView are both Strings and use %@.
HOME_STRING_ARGUMENT = re.compile(r'\\\((?:errorMessage|status\.text)\)')
HOME_CONDITIONAL = re.compile(
    r'(?:\bXauXatPrimaryButton\(\s*label:\s*|\btitle:\s*)[^"\n?]*\?\s*'
    r'("(?:[^"\\]|\\.)*")\s*:\s*("(?:[^"\\]|\\.)*")'
)
LITERAL = re.compile(
    r'(?:\bXauXatPrimaryButton\(\s*label:\s*|\b(?:Text|Button|Label|Toggle|Picker|Section|TextField|SecureField|'
    r'NSLocalizedString|accessibilityLabel|accessibilityHint|alert|navigationTitle|'
    r'XauXatSectionTitle)\(\s*|\b(?:localized|title|subtitle):\s*)'
    r'("(?:[^"\\]|\\.)*")'
)
BASE = {"Chats", "Contacts", "Vault", "Settings", "App Lock", "Private connection",
        "No conversations yet.", "Search conversations", "Search contacts",
        "Enter vault PIN", "Change vault PIN", "CONTINUE PRIVATELY", "Scan QR code"}


def signature(text):
    return sorted((int(token[1:].split("$")[0]), token.split("$")[1]) if "$" in token
                  else (i, token[1:]) for i, token in enumerate(FORMAT.findall(text), 1))


def catalog(path):
    result = {}
    for n, line in enumerate(path.read_text(encoding="utf-8-sig").splitlines(), 1):
        if not line.startswith('"'):
            continue
        match = ENTRY.fullmatch(line.strip())
        if not match:
            raise ValueError(f"{path}:{n}: invalid strings entry")
        key, value = map(json.loads, match.groups())
        if key in result:
            raise ValueError(f"{path}:{n}: duplicate {key!r}")
        result[key] = value
    return result


def keys(paths):
    found = set()
    for folder in paths:
        for path in folder.rglob("*.swift"):
            source = path.read_text(encoding="utf-8")
            literals = LITERAL.findall(source)
            if path.name == "XauXatHomeView.swift":
                for choices in HOME_CONDITIONAL.findall(source):
                    literals.extend(choices)
                literals = [HOME_STRING_ARGUMENT.sub("%@", value) for value in literals]
            for literal in literals:
                if r"\(" in literal or not re.search("[A-Za-z]", literal):
                    continue
                try:
                    found.add(json.loads(literal))
                except json.JSONDecodeError:
                    continue  # Swift-specific escapes
    return found - {"XauXat", "XauXat Plus", "Plus", "OK"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--gaps", metavar="LOCALE", help="print missing literal keys")
    parser.add_argument("--strict", action="store_true", help="fail on any missing literal")
    args = parser.parse_args()
    errors = 0
    locales = sorted(p.stem for p in IOS.glob("*.lproj") if p.stem != "en")
    for folder, sources, required in [
        (IOS, [IOS / "Shared", IOS / "SimpleXChat"], BASE),
        (IOS / "SimpleX NSE", [IOS / "SimpleX NSE"], {"XauXat call", "new activity"}),
        (IOS / "SimpleX SE", [IOS / "SimpleX SE"], {"Cancel", "Share"}),
    ]:
        discovered = keys(sources) | required
        print(f"{folder.name}: {len(discovered)} static source keys")
        for locale in locales:
            path = folder / f"{locale}.lproj" / "Localizable.strings"
            translated = catalog(path)
            missing = discovered - translated.keys()
            formats = [k for k, v in translated.items() if signature(k) != signature(v)]
            print(f"  {locale:8} {len(translated):4} entries, {len(missing):4} missing, "
                  f"{len(formats)} formats to review")
            if args.gaps == locale:
                for key in sorted(missing):
                    print(f"    missing {key!r}")
                for key in formats:
                    print(f"    format {key!r} -> {translated[key]!r}")
            if translated.get("https://", "https://") != "https://":
                print("    translated URL scheme")
                errors += 1
            for key, value in translated.items():
                if key.endswith("(24 hours)") and "24" not in value:
                    print(f"    missing deletion window in {key!r}")
                    errors += 1
            for key in required & missing:
                print(f"    required key absent: {key!r}")
                errors += 1
            errors += len(formats)
            if args.strict:
                errors += len(missing)
    raise SystemExit(1 if errors else 0)


if __name__ == "__main__":
    main()
