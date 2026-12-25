#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT

# Compile the production voice encoding settings and M4A padding removal and
# run them on recordings written by the system AAC encoder.
python3 - "$root" "$temp" <<'PY'
from pathlib import Path
import sys
import textwrap

root, out = map(Path, sys.argv[1:])
audio = (root / "apps/ios/Shared/Model/AudioRecPlay.swift").read_text(encoding="utf-8")

def declaration(marker):
    start = audio.index(marker)
    brace = audio.index("{", start)
    depth, end = 1, brace + 1
    while depth:
        depth += (audio[end] == "{") - (audio[end] == "}")
        end += 1
    return audio[start:end]

player = "\n".join(textwrap.dedent(declaration(marker)) for marker in (
    "    static func removeContainerPadding(at url: URL)", "    private static func decodedEnds(of url: URL)"))
(out / "Production.swift").write_text("\n".join([
    "import AVFoundation",
    declaration("enum XauXatVoiceEncoding"),
    declaration("enum XauXatM4APadding"),
    "enum AudioPlayer {\n" + textwrap.indent(player, "    ") + "\n}",
]), encoding="utf-8")
PY
swiftc -O -suppress-warnings "$temp/Production.swift" "$root/scripts/ios/voice-container-tests/main.swift" -o "$temp/voice-container"
"$temp/voice-container" "$temp/work"
