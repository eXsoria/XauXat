"""Pin public inputs and separate the unsigned build from the signing machine."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import sys
import urllib.request

SOURCE = "9c383f94f70df913935ce50cde683107a5cce5a7"
DIRECTORY = "dfa43d9f8819d15d14bba8d1dc1210fa8eb272349ac1cb9b2ec8a9e1ec0a5e8b"
UPSTREAM = ("https://raw.githubusercontent.com/simplex-chat/simplex-chat/"
            "3d1abbbb916dc742f3fec82fe2901d813be73a40/src/Simplex/Chat/Operators/Presets.hs")


def require(ok):
    if not ok:
        raise RuntimeError("Unexpected XauXat 2.0 release input")


def encode(value):
    return (json.dumps(value, sort_keys=True, separators=(",", ":")) + "\n").encode()


def directory():
    # Same eleven public pins. Preserve smp8 as destination and try smp10 before smp9.
    with urllib.request.urlopen(UPSTREAM, timeout=30) as response:
        source = response.read(65536)
    require(hashlib.sha256(source).hexdigest() == "ffe49464398268d39d7345519f47f1240341e7985b969ed4d8f0fd166be7a6b7")
    section = source.decode().split("enabledSimplexChatSMPServers =\n", 1)[1].split("]", 1)[0]
    entries = re.findall(r'"smp://([\w-]{43}=)@smp\d+\.simplex\.im,([a-z2-7]{56}\.onion)"', section)
    entries[1], entries[2] = entries[2], entries[1]
    content = encode(dict(enabled=True, routers=[dict(pin=p, onion=o, port=5223) for p, o in entries]))
    require(len(entries) == 11 and hashlib.sha256(content).hexdigest() == DIRECTORY)
    return content


def beta_declaration(app, build):
    if os.environ.get("APPROVED_EXEMPTION") != "true":
        return
    require(build == "372" and os.environ["NEXT_SHA"] == "9c383f94f70df913935ce50cde683107a5cce5a7")
    path = app / "Info.plist"
    info = plistlib.loads(path.read_bytes())
    require(info["CFBundleIdentifier"] == "pt.exsoria.xauxat" and info["CFBundleVersion"] == build
            and info["CFBundleShortVersionString"] == "2.0" and "ITSAppUsesNonExemptEncryption" not in info)
    info["ITSAppUsesNonExemptEncryption"] = False
    path.write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
    require(plistlib.loads(path.read_bytes()) == info)


def main():
    mode, location = sys.argv[1:]
    path = Path(location)
    build = os.environ["XAUXAT_BUILD_NUMBER"]
    require(os.environ["NEXT_SHA"] == SOURCE and re.fullmatch("[1-9][0-9]{0,3}", build))
    if mode == "prepare":
        with path.open("xb") as f:
            f.write(directory())
        return
    require(mode in ("strip", "restore") and path.is_dir() and not path.is_symlink())
    require(not any(p.is_symlink() for p in path.rglob("*")))
    info = plistlib.loads((path / "Info.plist").read_bytes())
    require(info["CFBundleShortVersionString"] == "2.0" and info["CFBundleVersion"] == build)
    require(info["CFBundleIdentifier"] == "pt.exsoria.xauxat" and info["CFBundleDisplayName"] == "XauXat")
    require("ITSAppUsesNonExemptEncryption" not in info)
    files = {"XauOperators.json": directory(),
             "XauAccess.json": encode(dict(build=build, version="2.0", terms="https://simplex.chat/privacy/",
                                          source="https://github.com/eXsoria/XauXat-Next/tree/" + SOURCE))}
    for name, content in files.items():
        dest = path / name
        if mode == "strip":
            require(list(path.rglob(name)) == [dest] and dest.read_bytes() == content)
            dest.unlink()
        else:
            require(not list(path.rglob(name)))
            with dest.open("xb") as f:
                f.write(content)
    if mode == "restore":
        beta_declaration(path, build)


if __name__ == "__main__":
    main()
