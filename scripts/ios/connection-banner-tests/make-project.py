"""Build a simulator app that puts the connection status above the real home header and navigation."""
from pathlib import Path
import re
import shutil
import sys

root, out = map(Path, sys.argv[1:])
fixtures = root / "scripts/ios/connection-banner-tests"
shared = root / "apps/ios/Shared"
out.mkdir(parents=True, exist_ok=True)
for name in ("Harness.swift", "UITests.swift"):
    shutil.copyfile(fixtures / name, out / name)


def cut(text, start, end):
    begin = text.index(start)
    return text[begin:text.index(end, begin)]


content = (shared / "ContentView.swift").read_text(encoding="utf-8")
home = (shared / "Views/XauXatHomeView.swift").read_text(encoding="utf-8")
style = (shared / "Views/XauXatSettingsStyle.swift").read_text(encoding="utf-8")
navigation = (shared / "Views/Helpers/NavStackCompat.swift").read_text(encoding="utf-8")
voice = (shared / "Views/Chat/ComposeMessage/VoiceRecordingControls.swift").read_text(encoding="utf-8")
theme = (root / "apps/ios/SimpleXChat/Theme/ThemeTypes.swift").read_text(encoding="utf-8")
colors = (root / "apps/ios/SimpleXChat/Theme/Color.swift").read_text(encoding="utf-8")

# The status model has no UI dependency; it is also compiled and checked on the host.
status = cut(content, "enum XauXatConnectionStatus: Equatable {", "\n// The status is a row of its own")
(out / "Status.swift").write_text("import Foundation\n\n" + status, encoding="utf-8")

# The row, its layout, the home header, the navigation container and the logo are
# the app's own declarations. Only file-level access is widened.
parts = [
    "import SwiftUI\nimport UIKit\n",
    cut(colors, "extension Color {\n    public init(_ argb:", "    public init(_ r: Int") + "}\n",
    next(line for line in theme.splitlines() if line.startswith("public let xauXatDarkBackground =")) + "\n",
    cut(voice, "func xauXatChampagne(", "\nlet xauXatRecordingColor"),
    cut(style, "struct XauXatPalette", "struct XauXatSectionTitle"),
    cut(home, "private enum XauXatTab:", "struct XauXatPrimaryButton:"),
    cut(home, "private struct XauXatNavigationSurface:", "// Pin the owner's identity"),
    cut(home, "private struct XauXatBottomNavigation<", "private struct XauXatNewChatSheet:"),
    navigation[navigation.index("struct NavStackCompat"):],
    cut(content, "// The status is a row of its own", "struct XauXatOpeningView: View {"),
    content[content.index("// Both sizes use the original opening artwork"):],
]
production = "\n".join(parts).replace("private struct ", "struct ").replace("private enum XauXatTab:", "enum XauXatTab:")
(out / "Production.swift").write_text(production, encoding="utf-8")

assets = out / "Assets.xcassets"
if assets.exists():
    shutil.rmtree(assets)
assets.mkdir()
(assets / "Contents.json").write_text('{"info":{"author":"xcode","version":1}}\n', encoding="utf-8")
shutil.copytree(shared / "Assets.xcassets/xauxat-mask.imageset", assets / "xauxat-mask.imageset")
# The app's own translations, so the row is measured with its real Portuguese text.
for language in ("en", "pt"):
    folder = out / f"{language}.lproj"
    folder.mkdir(exist_ok=True)
    shutil.copyfile(root / f"apps/ios/{language}.lproj/Localizable.strings", folder / "Localizable.strings")

project = out / "ConnectionBannerHarness.xcodeproj"
project.mkdir(exist_ok=True)
objects = []


def add(ident, body):
    assert all(not line.startswith(ident + " =") for line in objects), ident
    objects.append(f"{ident} = {{{body}}};")


add("P", "isa=PBXProject; buildConfigurationList=PC; compatibilityVersion=\"Xcode 14.0\"; developmentRegion=en; knownRegions=(en,pt,Base); mainGroup=G; productRefGroup=PG; projectDirPath=\"\"; projectRoot=\"\"; targets=(A,T); attributes={LastUpgradeCheck=1600; TargetAttributes={T={TestTargetID=A;};};};")
add("G", "isa=PBXGroup; children=(F1,F2,F3,F4,F5,F6,F7,PG); sourceTree=\"<group>\";")
add("PG", "isa=PBXGroup; name=Products; children=(AP,TP); sourceTree=\"<group>\";")
for ident, path, kind in [("F1", "Harness.swift", "sourcecode.swift"), ("F2", "Production.swift", "sourcecode.swift"),
                          ("F3", "Status.swift", "sourcecode.swift"), ("F4", "UITests.swift", "sourcecode.swift"),
                          ("F5", "Assets.xcassets", "folder.assetcatalog"), ("F6", "en.lproj", "folder"), ("F7", "pt.lproj", "folder")]:
    add(ident, f'isa=PBXFileReference; lastKnownFileType={kind}; path={path}; sourceTree="<group>";')
add("AP", 'isa=PBXFileReference; explicitFileType=wrapper.application; path=ConnectionBannerHarness.app; sourceTree=BUILT_PRODUCTS_DIR;')
add("TP", 'isa=PBXFileReference; explicitFileType=wrapper.cfbundle; path=ConnectionBannerHarnessUITests.xctest; sourceTree=BUILT_PRODUCTS_DIR;')
for ident, ref in [("B1", "F1"), ("B2", "F2"), ("B3", "F3"), ("B4", "F4"), ("B5", "F5"), ("B6", "F6"), ("B7", "F7")]:
    add(ident, f"isa=PBXBuildFile; fileRef={ref};")
add("AS", "isa=PBXSourcesBuildPhase; buildActionMask=2147483647; files=(B1,B2,B3); runOnlyForDeploymentPostprocessing=0;")
add("RES", "isa=PBXResourcesBuildPhase; buildActionMask=2147483647; files=(B5,B6,B7); runOnlyForDeploymentPostprocessing=0;")
add("TS", "isa=PBXSourcesBuildPhase; buildActionMask=2147483647; files=(B4); runOnlyForDeploymentPostprocessing=0;")
add("A", 'isa=PBXNativeTarget; buildConfigurationList=AC; buildPhases=(AS,RES); buildRules=(); dependencies=(); name=ConnectionBannerHarness; productName=ConnectionBannerHarness; productReference=AP; productType="com.apple.product-type.application";')
add("T", 'isa=PBXNativeTarget; buildConfigurationList=TC; buildPhases=(TS); buildRules=(); dependencies=(DEP); name=ConnectionBannerHarnessUITests; productName=ConnectionBannerHarnessUITests; productReference=TP; productType="com.apple.product-type.bundle.ui-testing";')
add("DEP", "isa=PBXTargetDependency; target=A; targetProxy=PX;")
add("PX", "isa=PBXContainerItemProxy; containerPortal=P; proxyType=1; remoteGlobalIDString=A; remoteInfo=ConnectionBannerHarness;")
common = 'SDKROOT=iphoneos; IPHONEOS_DEPLOYMENT_TARGET=15.0; SWIFT_VERSION=5.0; CODE_SIGNING_ALLOWED=NO; TARGETED_DEVICE_FAMILY=1; GENERATE_INFOPLIST_FILE=YES; CURRENT_PROJECT_VERSION=1; MARKETING_VERSION=1.0; PRODUCT_NAME="$(TARGET_NAME)";'
for prefix, settings in [("P", common), ("A", 'PRODUCT_BUNDLE_IDENTIFIER=pt.exsoria.connection-banner-harness; INFOPLIST_KEY_UILaunchScreen_Generation=YES; INFOPLIST_KEY_UIApplicationSceneManifest_Generation=YES;'), ("T", 'PRODUCT_BUNDLE_IDENTIFIER=pt.exsoria.connection-banner-harness.tests; TEST_TARGET_NAME=ConnectionBannerHarness;')]:
    add(prefix + "C", f'isa=XCConfigurationList; buildConfigurations=({prefix}D,{prefix}R); defaultConfigurationIsVisible=0; defaultConfigurationName=Debug;')
    for suffix, name in [("D", "Debug"), ("R", "Release")]:
        add(prefix + suffix, f'isa=XCBuildConfiguration; name={name}; buildSettings={{{settings} SWIFT_OPTIMIZATION_LEVEL="-Onone";}};')
# Xcode project object IDs are hexadecimal, even though the aliases above are
# easier to audit. Replace identifiers as complete tokens only.
ids = {line.split(" =", 1)[0]: f"{index:024X}" for index, line in enumerate(objects, 1)}
pbx = "// !$*UTF8*$!\n{archiveVersion=1; classes={}; objectVersion=56; objects={\n" + "\n".join(objects) + "\n}; rootObject=P;}\n"
pbx = re.sub(r"\b(" + "|".join(sorted(ids, key=len, reverse=True)) + r")\b", lambda match: ids[match[0]], pbx)
(project / "project.pbxproj").write_text(pbx)
schemes = project / "xcshareddata/xcschemes"
schemes.mkdir(parents=True, exist_ok=True)


def reference(ident, name):
    return f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{ids[ident]}" BuildableName="{name}" BlueprintName="{name.split(".")[0]}" ReferencedContainer="container:ConnectionBannerHarness.xcodeproj"/>'


app, tests = reference("A", "ConnectionBannerHarness.app"), reference("T", "ConnectionBannerHarnessUITests.xctest")
(schemes / "ConnectionBannerHarness.xcscheme").write_text(f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="1600" version="1.3">
<BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries>
<BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="NO" buildForArchiving="NO" buildForAnalyzing="YES">{app}</BuildActionEntry>
<BuildActionEntry buildForTesting="YES" buildForRunning="NO" buildForProfiling="NO" buildForArchiving="NO" buildForAnalyzing="YES">{tests}</BuildActionEntry>
</BuildActionEntries></BuildAction>
<TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES"><Testables><TestableReference skipped="NO">{tests}</TestableReference></Testables></TestAction>
<LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" allowLocationSimulation="YES"><BuildableProductRunnable runnableDebuggingMode="0">{app}</BuildableProductRunnable></LaunchAction>
</Scheme>''')
