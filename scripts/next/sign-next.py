"""Sign the reviewed Next iPhone payload on a separate distribution runner."""
import datetime
import hashlib
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
import zipfile


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def output(*args):
    return subprocess.check_output(args, stderr=subprocess.DEVNULL)


def distribution_entitlements(profile, team, bundle_id, identity):
    # Match the certificate fingerprint format used by security find-identity.
    certs = {hashlib.sha1(cert).hexdigest().upper() for cert in profile["DeveloperCertificates"]}
    require(identity in certs, "Signing certificate is absent from the profile")
    expiry = profile["ExpirationDate"].replace(tzinfo=datetime.timezone.utc)
    require(expiry > datetime.datetime.now(datetime.timezone.utc), "Expired profile")
    ent = profile["Entitlements"]
    app_id = team + "." + bundle_id
    require("ProvisionedDevices" not in profile and not profile.get("ProvisionsAllDevices")
            and ent.get("get-task-allow") is False and ent.get("beta-reports-active") is True,
            "An App Store distribution profile is required")
    require(profile["TeamIdentifier"] == [team]
            and ent["com.apple.developer.team-identifier"] == team
            and ent["application-identifier"] == app_id, "Unexpected profile identity")
    groups = ent["keychain-access-groups"]
    require(app_id in groups or team + ".*" in groups, "Missing default Keychain entitlement")
    # Each target uses only its own Keychain. Do not copy the legacy app's
    # push, shared container, or notification extension capabilities.
    return {
        "application-identifier": app_id,
        "com.apple.developer.team-identifier": team,
        "keychain-access-groups": [app_id],
        "get-task-allow": False,
        "beta-reports-active": True,
    }


def check_target(bundle, executable, identifier, build):
    info = plistlib.loads((bundle / "Info.plist").read_bytes())
    require(info["CFBundleIdentifier"] == identifier and info["CFBundleExecutable"] == executable
            and info["CFBundleShortVersionString"] == "2.0" and info["CFBundleVersion"] == build,
            "Unexpected bundle, version or build number")
    require(not (bundle / "embedded.mobileprovision").exists(), "Already provisioned payload")
    subprocess.run(["xcrun", "lipo", bundle / executable, "-verify_arch", "arm64"], check=True)


def main():
    temp = Path(os.environ["RUNNER_TEMP"])
    team = os.environ["XAUXAT_DEVELOPMENT_TEAM"]
    build = os.environ["XAUXAT_BUILD_NUMBER"]
    require(re.fullmatch(r"[A-Z0-9]{10}", team) and re.fullmatch(r"[1-9][0-9]{0,3}", build),
            "Unexpected development team or build")
    keychain = temp / "xauxat-signing.keychain-db"
    identities = output("security", "find-identity", "-v", "-p", "codesigning", keychain)
    matches = re.findall(rb'\b([A-F0-9]{40}) "Apple Distribution:', identities)
    require(len(matches) == 1, "Expected one valid distribution identity")
    identity = matches[0].decode("ascii")
    payload = temp / "next/Payload"
    app = payload / "XauXatNext.app"
    share = app / "PlugIns/Share.appex"
    framework = app / "Frameworks/TorRuntime.framework"
    ipa = temp / "next.ipa"
    require(not ipa.exists() and not payload.is_symlink() and list(payload.iterdir()) == [app],
            "Expected one unsigned application and an unused IPA path")
    for path in payload.rglob("*"):
        require(not path.is_symlink() and (path.is_dir() or path.is_file() and path.stat().st_nlink == 1),
                "Unexpected link or special file in payload")
        if path.suffix in (".app", ".appex", ".framework", ".dylib", ".xpc"):
            require(path in (app, share, framework), "Unexpected embedded code")
    require(list((app / "PlugIns").iterdir()) == [share]
            and list((app / "Frameworks").iterdir()) == [framework], "Unexpected bundle layout")
    for name in ("XauAccess.json", "XauOperators.json"):
        require((app / name).stat().st_size and not (share / name).exists(), "Check operator inputs")
    targets = (
        (share, "Share", "pt.exsoria.xauxat.share", "XAUXAT_SHARE_PROFILE"),
        (app, "XauXatNext", "pt.exsoria.xauxat", "XAUXAT_MAIN_PROFILE"),
    )
    expected = {}
    for bundle, executable, bundle_id, variable in targets:
        check_target(bundle, executable, bundle_id, build)
        raw = temp / (variable + ".mobileprovision")
        profile = plistlib.loads(output("security", "cms", "-D", "-i", raw))
        expected[bundle] = distribution_entitlements(profile, team, bundle_id, identity)
        shutil.copyfile(raw, bundle / "embedded.mobileprovision")

    sign = ["codesign", "--force", "--sign", identity, "--keychain", keychain, "--timestamp=none"]
    subprocess.run([*sign, framework], check=True)
    with tempfile.TemporaryDirectory(dir=temp) as staging:
        for bundle, entitlements in expected.items():
            path = Path(staging) / (bundle.name + ".plist")
            path.write_bytes(plistlib.dumps(entitlements))
            subprocess.run([*sign, "--generate-entitlement-der", "--entitlements", path, bundle],
                           check=True)
            actual = plistlib.loads(output("codesign", "-d", "--entitlements", ":-", bundle))
            require(actual == entitlements, "Unexpected signed entitlements")
    for bundle in (framework, share, app):
        subprocess.run(["codesign", "--verify", "--strict", "--deep", bundle], check=True)
    subprocess.run(["ditto", "-c", "-k", "--norsrc", "--keepParent", payload, ipa], check=True)
    with zipfile.ZipFile(ipa) as archive:
        require(archive.testzip() is None, "Damaged IPA")
        for binary in (app / "XauXatNext", share / "Share", framework / "TorRuntime"):
            item = archive.getinfo(binary.relative_to(payload.parent).as_posix())
            require(item.file_size and (item.external_attr >> 16) & 0o111, "Missing executable in IPA")
    print(f"Verified signed XauXat 2.0 ({build}) with Share and TorRuntime")


if __name__ == "__main__":
    main()
