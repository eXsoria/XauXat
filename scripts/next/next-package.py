"""Pin public inputs and separate the unsigned build from the signing machine."""
import base64
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import runpy
import sys
import urllib.request

SOURCE = "4ed4ddb35f3acc9d3b9b6582c7fd281c20167c96"
DIRECTORY = "0cf84a405856c2dd57e4d8ac38b2d4d14c033dfa42cc6739c926e639f7a65345"
UPSTREAM = ("https://raw.githubusercontent.com/simplex-chat/simplex-chat/"
            "3d1abbbb916dc742f3fec82fe2901d813be73a40/src/Simplex/Chat/Operators/Presets.hs")

XFTP_UPSTREAM = ("https://raw.githubusercontent.com/simplex-chat/simplexmq/"
                 "efaad8e73436d60f5052f07dda6b71151ad5039b/src/Simplex/FileTransfer/Client/Presets.hs")
GROUP = "group.pt.exsoria.xauxat"
PUSH = "XauXatNotificationServerBase64"
PROVIDER = "XauPushEnvironment"
GROUP_KEY = "XauShareAppGroup"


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
    with urllib.request.urlopen(XFTP_UPSTREAM, timeout=30) as response:
        files = response.read(65537)
    require(hashlib.sha256(files).hexdigest() == "c9a6c33a044815697b1ffa2a9e6281afdf1b1b43b6546c57e3ed509ffeea7f23")
    return encode_directory(source, files)


def encode_directory(source, files):
    """Parse independently verified upstream bytes and enforce the approved directory digest."""
    section = source.decode().split("enabledSimplexChatSMPServers =\n", 1)[1].split("]", 1)[0]
    entries = re.findall(r'"smp://([\w-]{43}=)@smp\d+\.simplex\.im,([a-z2-7]{56}\.onion)"', section)
    require(len(entries) == 11)
    entries[1], entries[2] = entries[2], entries[1]
    transfers = re.findall(r'"xftp://([\w-]{43}=)@(xftp\d+\.simplex\.im),([a-z2-7]{56}\.onion)"', files.decode())
    content = encode(dict(enabled=True, routers=[dict(pin=p, onion=o, port=5223) for p, o in entries],
                          xftp=[dict(pin=p, host=h, onion=o, port=443) for p, h, o in transfers]))
    if len(transfers) != 6:
        raise RuntimeError("Unexpected XFTP directory count")
    if hashlib.sha256(content).hexdigest() != DIRECTORY:
        raise RuntimeError("SMP/XFTP directory digest mismatch; review the pinned inputs")
    return content


def notification_address():
    # The original release endpoint is public and validated in this checkout.
    verifier = runpy.run_path(str(Path(__file__).resolve().parents[1] / "ios/verify-notification-configuration.py"))
    address = verifier["release_server"]()
    pin = base64.urlsafe_b64decode(address.split("://", 1)[1].split("@", 1)[0])
    require(len(pin) == 32 and any(pin))
    return base64.b64encode(address.encode("ascii")).decode("ascii")


def call_relays():
    # Use the reviewed 379 preset from this checkout, never from the
    # unsigned payload. Do not copy its credentials to the public tree or logs.
    source = Path(__file__).resolve().parents[2] / "apps/ios/Shared/Views/Call/WebRTCClient.swift"
    url = "turns:turn.simplex.im:443?transport=tcp"
    lines = [line.strip() for line in source.read_text(encoding="utf-8").splitlines() if url in line]
    require(len(lines) == 1 and hashlib.sha256(lines[0].encode()).hexdigest() ==
            "588f6d7564ec02cabbae8a4a14eedf1c81887af162fd4d64aec2628713826544")
    match = re.fullmatch(r'WebRTC\.RTCIceServer\(urlStrings: \["' + re.escape(url)
                         + r'"\], username: "([!-~]{1,512})", credential: "([!-~]{1,512})"\),', lines[0])
    require(match is not None)
    value = encode([dict(urls=[url], username=match[1], credential=match[2])])
    return base64.b64encode(value).decode("ascii")


def approved_exemption(build, revision):
    # Build-specific declaration confirmed by the distributor for 2.0 (382).
    return (build, revision) == ("382", "4ed4ddb35f3acc9d3b9b6582c7fd281c20167c96")


def configure(app, restore):
    targets = (
        (app, {PUSH: notification_address() if restore else None, PROVIDER: "production",
               GROUP_KEY: GROUP}),
        (app / "PlugIns/Share.appex", {GROUP_KEY: GROUP}),
        (app / "PlugIns/NotificationService.appex", {}),
    )
    for bundle, values in targets:
        path = bundle / "Info.plist"
        info = plistlib.loads(path.read_bytes())
        require(not set(info).intersection({PUSH, PROVIDER, GROUP_KEY,
                                           "XauXatCallRelaysBase64", "ITSAppUsesNonExemptEncryption"}))
        modes = info.get("UIBackgroundModes", [])
        require(modes == (["voip"] if bundle == app else []))
        if restore:
            info.update(values)
            if bundle == app:
                info["UIBackgroundModes"] = [*modes, "remote-notification"]
                info["XauXatCallRelaysBase64"] = call_relays()
                if approved_exemption(info.get("CFBundleVersion"), SOURCE):
                    info["ITSAppUsesNonExemptEncryption"] = False
            path.write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))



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
    configure(path, mode == "restore")


if __name__ == "__main__":
    main()
