"""Sign the reviewed Next iPhone payload on a separate distribution runner."""
import datetime
import hashlib
import os
from pathlib import Path
import plistlib
import re
import runpy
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
    # Keep private Keychains and grant only reviewed capabilities.
    rights = {
        "application-identifier": app_id,
        "com.apple.developer.team-identifier": team,
        "keychain-access-groups": [app_id],
        "get-task-allow": False,
        "beta-reports-active": True,
    }
    if bundle_id in ("pt.exsoria.xauxat", "pt.exsoria.xauxat.share"):
        group = "group.pt.exsoria.xauxat"
        require(group in ent.get("com.apple.security.application-groups", []), "Missing Share App Group")
        rights["com.apple.security.application-groups"] = [group]
    if bundle_id == "pt.exsoria.xauxat":
        require(ent.get("aps-environment") == "production", "Missing production APNs")
        rights["aps-environment"] = "production"
    # Next NSE has no account keys, App Group, Tor or filtering entitlement.
    return rights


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
    service = app / "PlugIns/NotificationService.appex"
    framework = app / "Frameworks/TorRuntime.framework"
    rtc = app / "Frameworks/WebRTC.framework"
    frameworks = [framework]
    if rtc.is_dir():
        frameworks.append(rtc)
    ipa = temp / "next.ipa"
    require(not ipa.exists() and not payload.is_symlink() and list(payload.iterdir()) == [app],
            "Expected one unsigned application and an unused IPA path")
    for path in payload.rglob("*"):
        require(not path.is_symlink() and (path.is_dir() or path.is_file() and path.stat().st_nlink == 1),
                "Unexpected link or special file in payload")
        if path.suffix in (".app", ".appex", ".framework", ".dylib", ".xpc"):
            require(path in (app, share, service, *frameworks), "Unexpected embedded code")
    require(set((app / "PlugIns").iterdir()) == {share, service}
            and set((app / "Frameworks").iterdir()) == set(frameworks), "Unexpected bundle layout")
    dependencies = output("xcrun", "otool", "-L", str(app / "XauXatNext")).decode()
    require("TorRuntime.framework/TorRuntime" in dependencies, "Missing Tor linkage")
    require(("WebRTC.framework/WebRTC" in dependencies) == (rtc in frameworks), "WebRTC linkage mismatch")
    for item in frameworks:
        binary = item / item.stem
        require(plistlib.loads((item / "Info.plist").read_bytes())["CFBundleExecutable"] == item.stem,
                "Unexpected framework executable")
        subprocess.run(["xcrun", "lipo", binary, "-verify_arch", "arm64"], check=True)
    for plugin in (share, service):
        require(not (plugin / "Frameworks").exists(), "Unexpected extension frameworks")
        require(not any((plugin / key).exists() for key in ("XauAccess.json", "XauOperators.json")),
                "Network inputs leaked to extension")
    app_info, share_info, service_info = [plistlib.loads((b / "Info.plist").read_bytes())
                                          for b in (app, share, service)]
    group = "group.pt.exsoria.xauxat"
    package = runpy.run_path(str(Path(__file__).with_name("next-package.py")))
    require(app_info.get("XauXatCallRelaysBase64") == package["call_relays"](),
            "Invalid TURN preset")
    approved = package["approved_exemption"](app_info.get("CFBundleVersion"), package["SOURCE"])
    require((app_info.get("ITSAppUsesNonExemptEncryption") is False) if approved else
            "ITSAppUsesNonExemptEncryption" not in app_info, "Unexpected export declaration")
    push = "XauXatNotificationServerBase64"
    require(app_info.get("XauShareAppGroup") == share_info.get("XauShareAppGroup") == group
            and app_info.get("XauPushEnvironment") == "production" and app_info.get(push)
            and app_info.get("UIBackgroundModes") == ["voip", "remote-notification"],
            "Missing Share or APNs configuration")
    require(not set(share_info).intersection({push, "XauPushEnvironment", "XauXatCallRelaysBase64"})
            and not set(service_info).intersection({push, "XauPushEnvironment", "XauShareAppGroup",
                                                   "XauXatCallRelaysBase64"}),
            "Unexpected extension configuration")
    require(service_info["NSExtension"]["NSExtensionPointIdentifier"] == "com.apple.usernotifications.service"
            and service_info["NSExtension"]["NSExtensionPrincipalClass"] == "NotificationService.NotificationService",
            "Unexpected notification service")

    for name in ("XauAccess.json", "XauOperators.json"):
        require((app / name).stat().st_size and not (share / name).exists(), "Check operator inputs")
    targets = (
        (share, "Share", "pt.exsoria.xauxat.share", "XAUXAT_SHARE_PROFILE"),
        (service, "NotificationService", "pt.exsoria.xauxat.notification-service", "XAUXAT_NSE_PROFILE"),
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
    for item in frameworks:
        subprocess.run([*sign, item], check=True)
    with tempfile.TemporaryDirectory(dir=temp) as staging:
        for bundle, entitlements in expected.items():
            path = Path(staging) / (bundle.name + ".plist")
            path.write_bytes(plistlib.dumps(entitlements))
            subprocess.run([*sign, "--generate-entitlement-der", "--entitlements", path, bundle],
                           check=True)
            actual = plistlib.loads(output("codesign", "-d", "--entitlements", ":-", bundle))
            require(actual == entitlements, "Unexpected signed entitlements")
    for bundle in (*frameworks, share, service, app):
        subprocess.run(["codesign", "--verify", "--strict", "--deep", bundle], check=True)
    subprocess.run(["ditto", "-c", "-k", "--norsrc", "--keepParent", payload, ipa], check=True)
    with zipfile.ZipFile(ipa) as archive:
        require(archive.testzip() is None, "Damaged IPA")
        for binary in (app / "XauXatNext", share / "Share", service / "NotificationService",
                       *(item / item.stem for item in frameworks)):
            item = archive.getinfo(binary.relative_to(payload.parent).as_posix())
            require(item.file_size and (item.external_attr >> 16) & 0o111, "Missing executable in IPA")
    print(f"Verified signed XauXat 2.0 ({build}) with Share, protected notification extension and TorRuntime")


if __name__ == "__main__":
    main()
