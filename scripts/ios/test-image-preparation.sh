#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT

# Compile the production preparation of message images, previews and picked
# image files, and run it on generated pictures. UIKit runs natively on the
# host as a Mac Catalyst command-line binary, so no simulator is involved.
python3 - "$root" "$temp" <<'PY'
from pathlib import Path
import sys

root, out = map(Path, sys.argv[1:])
images = (root / "apps/ios/SimpleXChat/ImageUtils.swift").read_text(encoding="utf-8")
files = (root / "apps/ios/SimpleXChat/FileUtils.swift").read_text(encoding="utf-8")
compose = (root / "apps/ios/Shared/Views/Chat/ComposeMessage/ComposeView.swift").read_text(encoding="utf-8")

def declaration(marker, source=images):
    start = source.index(marker)
    brace = source.index("{", start)
    depth, end = 1, brace + 1
    while depth:
        depth += (source[end] == "{") - (source[end] == "}")
        end += 1
    return source[start:end]

def line(source, marker):
    return next(text for text in source.splitlines() if text.startswith(marker))

(out / "Production.swift").write_text("\n".join([
    "import UIKit",
    "import ImageIO",
    "import OSLog",
    "let logger = Logger()",
    line(files, "public let MAX_IMAGE_SIZE"),
    line(images, "private let messagePhotoBytes").removeprefix("private "),
    line(images, "private let preferredJPEGQuality"),
    line(images, "private let lowestJPEGQuality"),
    line(images, "private func pixelBudget("),
    # The loader every picker and paste goes through, in the enum it belongs to.
    "enum UploadContent {",
    "    case simpleImage(image: UIImage)",
    "    case animatedImage(image: UIImage)",
    declaration("    static func loadFromURL(", compose),
    "}",
] + [declaration(marker) for marker in (
    "public func pickedImage(from data: Data, forMessage: Bool)",
    "public func messageImage(from data: Data)",
    "private func reducedToPixelBudget(",
    "public func messageImageData(",
    "private func pixelSize(",
    "private func reduceSize(",
    "private func withinPixelBudget(",
    "public func resizeImageToDataSize(",
    "private func fitImage(",
    "public func resizeImageToStrSizeSync(",
    "public func resizeImage(",
    "private func imageHasAlphaChannel(",
    "public func imageHasAlpha(",
)]), encoding="utf-8")
PY
sdk=$(xcrun --sdk macosx --show-sdk-path)
xcrun --sdk macosx swiftc -O -suppress-warnings -target "$(uname -m)-apple-ios15.0-macabi" \
  -Fsystem "$sdk/System/iOSSupport/System/Library/Frameworks" \
  -I "$sdk/System/iOSSupport/usr/lib/swift" -L "$sdk/System/iOSSupport/usr/lib/swift" \
  "$temp/Production.swift" "$root/scripts/ios/image-preparation-tests/main.swift" -o "$temp/image-preparation"
"$temp/image-preparation"
