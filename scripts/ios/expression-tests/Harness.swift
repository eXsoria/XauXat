import SwiftUI
import CryptoKit
import ImageIO
import AVFoundation
import UniformTypeIdentifiers

@main
struct ExpressionsHarness: App {
    var body: some Scene { WindowGroup { HarnessView() } }
}

@MainActor
struct HarnessView: View {
    @State private var library: XauXatExpressionLibrary?
    @State private var result = "Checking privacy…"
    @State private var selected = "Nothing sent"
    @State private var show = true
    @State private var kind: XauXatExpressionKind = ProcessInfo.processInfo.arguments.contains("--limited") ? .sound : .sticker
    private let limited = ProcessInfo.processInfo.arguments.contains("--limited")

    var body: some View {
        VStack(spacing: 0) {
            Text("XauXat").font(.headline).padding()
            Divider()
            Text(result).font(.caption).accessibilityIdentifier("validation").padding()
            Spacer()
            HStack { Text("Sounds good! 👀").padding(12).background(Color.secondary.opacity(0.1)).cornerRadius(16); Spacer() }.padding()
            Text(selected).accessibilityIdentifier("selection").padding()
            HStack {
                Image(systemName: "plus")
                Text("Unsent draft stays here").foregroundColor(.secondary)
                Spacer()
                Image(systemName: "face.smiling")
                Image(systemName: "mic")
            }.padding().background(Color.secondary.opacity(0.06))
            if let library, show {
                XauXatExpressionsView(library: library, kind: $kind, allowStickers: !limited, allowSounds: true,
                                      allowPlayback: !limited, close: { show = false }) { item, _ in
                    selected = item.kind == .sticker ? "Sticker sent" : "Sound ready to send"
                    try? library.markUsed(item)
                }
                .frame(height: 320)
            }
        }
        .dynamicTypeSize(ProcessInfo.processInfo.arguments.contains("--large-text") ? .accessibility3 : .large)
        .task {
            do {
                // Keep UI scenarios independent from the library's adversarial
                // checks; XCTest runs those once in a dedicated test below.
                if ProcessInfo.processInfo.arguments.contains("--privacy") {
                    result = "Privacy checks passed: \(try await privacyChecks())"
                } else {
                    result = "Ready"
                }
                let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                library = try XauXatExpressionLibrary(directory: root, key: Data(repeating: 47, count: 32))
            } catch { result = "FAILED: \(error)" }
        }
    }
}

@MainActor
func privacyChecks() async throws -> Int {
    var checks = 0
    func check(_ value: Bool, _ name: String) throws {
        guard value else { throw NSError(domain: name, code: 1) }
        checks += 1
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let key = Data(repeating: 19, count: 32)
    let lib = try XauXatExpressionLibrary(directory: root, key: key)
    let permission = AVAudioSession.sharedInstance().recordPermission
    try lib.seedIfNeeded()
    try check(lib.items.count == 9, "seeded pack")
    try lib.seedIfNeeded()
    try check(lib.items.count == 9, "idempotent seed")
    try check(AVAudioSession.sharedInstance().recordPermission == permission, "no microphone request")
    let first = lib.items[0]
    let pixels = try lib.data(for: first)
    try check(UIImage(data: pixels) != nil, "valid sticker")
    let audio = lib.items.first { $0.kind == .sound }!
    let soundURL = root.appendingPathComponent("input.m4a")
    try lib.data(for: audio).write(to: soundURL)
    try check(AVAudioFile(forReading: soundURL).length > 0, "valid encoded sound")
    let taggedAudio = root.appendingPathComponent("tagged.m4a")
    let exporter = AVAssetExportSession(asset: AVURLAsset(url: soundURL), presetName: AVAssetExportPresetPassthrough)!
    exporter.outputURL = taggedAudio
    exporter.outputFileType = .m4a
    let title = AVMutableMetadataItem()
    title.identifier = .commonIdentifierTitle
    title.value = "PRIVATE_AUDIO_TITLE" as NSString
    exporter.metadata = [title]
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        exporter.exportAsynchronously { continuation.resume() }
    }
    try check(exporter.status == .completed && AVURLAsset(url: taggedAudio).commonMetadata.contains { $0.stringValue == "PRIVATE_AUDIO_TITLE" }, "tagged sound fixture")
    try await lib.importFile(taggedAudio, kind: .sound)
    let cleanAudio = root.appendingPathComponent("clean.m4a")
    try lib.data(for: lib.items.last!).write(to: cleanAudio)
    try check(!AVURLAsset(url: cleanAudio).commonMetadata.contains { $0.stringValue == "PRIVATE_AUDIO_TITLE" }, "audio tags stripped")
    try lib.toggleFavorite(first)
    try lib.markUsed(first)
    let reopened = try XauXatExpressionLibrary(directory: root, key: key)
    try check(reopened.items[0].favorite && reopened.items[0].lastUsed != nil, "favorites and recents survive relaunch")
    let manifest = try Data(contentsOf: root.appendingPathComponent("pack.sealed"))
    try check(manifest.range(of: Data("favorite".utf8)) == nil, "manifest encrypted")
    var wrongKeyRejected = false
    do { _ = try XauXatExpressionLibrary(directory: root, key: Data(repeating: 99, count: 32)) }
    catch { wrongKeyRejected = true }
    try check(wrongKeyRejected, "wrong key rejected")
    let asset = root.appendingPathComponent(first.id.uuidString + ".sealed")
    let sealed = try Data(contentsOf: asset)
    try check(sealed != pixels, "media encrypted")
    var tampered = sealed
    tampered[tampered.count - 1] ^= 1
    try tampered.write(to: asset)
    var tamperRejected = false
    do { _ = try lib.data(for: first) } catch { tamperRejected = true }
    try check(tamperRejected, "modified media rejected")
    try sealed.write(to: asset)
    let secondAsset = root.appendingPathComponent(lib.items[1].id.uuidString + ".sealed")
    let secondOriginal = try Data(contentsOf: secondAsset)
    try sealed.write(to: secondAsset)
    var swapRejected = false
    do { _ = try lib.data(for: lib.items[1]) } catch { swapRejected = true }
    try check(swapRejected, "swapped media rejected")
    try secondOriginal.write(to: secondAsset)
    // An input image carries GPS tags. Its rebuilt PNG must contain only pixels.
    let tagged = NSMutableData()
    let destination = CGImageDestinationCreateWithData(tagged, UTType.jpeg.identifier as CFString, 1, nil)!
    let image = UIImage(data: pixels)!.cgImage!
    CGImageDestinationAddImage(destination, image, [
        kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 38.72, kCGImagePropertyGPSLatitudeRef: "N", kCGImagePropertyGPSLongitude: 9.14, kCGImagePropertyGPSLongitudeRef: "W"],
        kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "PRIVATE_IMAGE_TAG", kCGImagePropertyExifDateTimeOriginal: "2026:10:26 16:00:00"],
        kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: "PRIVATE_AUTHOR"]
    ] as CFDictionary)
    guard CGImageDestinationFinalize(destination),
          let taggedSource = CGImageSourceCreateWithData(tagged, nil),
          let taggedProps = CGImageSourceCopyPropertiesAtIndex(taggedSource, 0, nil) as? [CFString: Any] else {
        throw NSError(domain: "tagged fixture encoding", code: 1)
    }
    let originalExif = taggedProps[kCGImagePropertyExifDictionary] as? NSDictionary
    print("EXPRESSION_SOURCE_METADATA: \(taggedProps)")
    // ImageIO may omit optional date/author tags in a generated fixture. Prove
    // location and the private comment exist before checking the rebuilt image;
    // reject date/author on output too, whether this encoder emitted them or not.
    try check(taggedProps[kCGImagePropertyGPSDictionary] != nil
              && originalExif?[kCGImagePropertyExifUserComment] as? String == "PRIVATE_IMAGE_TAG", "tagged fixture has private GPS and comment")
    let clean = try XauXatExpressionLibrary.normalizeSticker(tagged as Data)
    let source = CGImageSourceCreateWithData(clean as CFData, nil)!
    let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)! as NSDictionary
    let cleanGPS = props[kCGImagePropertyGPSDictionary] as? NSDictionary
    let cleanExif = props[kCGImagePropertyExifDictionary] as? NSDictionary
    let cleanTIFF = props[kCGImagePropertyTIFFDictionary] as? NSDictionary
    // ImageIO can synthesize technical EXIF fields. The source's location,
    // personal comment, capture date and author must never survive re-encoding.
    print("EXPRESSION_SANITIZED_METADATA: \(props)")
    try check(cleanGPS?[kCGImagePropertyGPSLatitude] == nil
              && cleanGPS?[kCGImagePropertyGPSLongitude] == nil
              && cleanExif?[kCGImagePropertyExifUserComment] == nil
              && cleanExif?[kCGImagePropertyExifDateTimeOriginal] == nil
              && cleanTIFF?[kCGImagePropertyTIFFArtist] == nil, "private image metadata stripped")
    let imported = root.appendingPathComponent("PRIVATE_TITLE.png")
    try (tagged as Data).write(to: imported)
    try await lib.importFile(imported, kind: .sticker)
    try check(lib.items.last?.title == "PRIVATE_TITLE", "local import")
    let sealedManifest = try Data(contentsOf: root.appendingPathComponent("pack.sealed"))
    try check(sealedManifest.range(of: Data("PRIVATE_TITLE".utf8)) == nil, "import title encrypted")
    try await lib.importStickerPhoto(tagged as Data)
    let photoSticker = lib.items.last!
    try check(photoSticker.kind == .sticker && !photoSticker.builtin && !photoSticker.favorite, "photo added to my pack")
    let photoData = try lib.data(for: photoSticker)
    let photoSource = CGImageSourceCreateWithData(photoData as CFData, nil)!
    let photoProps = CGImageSourceCopyPropertiesAtIndex(photoSource, 0, nil)! as NSDictionary
    try check(CGImageSourceGetType(photoSource)! as String == UTType.png.identifier, "photo stored as PNG")
    try check(photoProps[kCGImagePropertyGPSDictionary] == nil
              && (photoProps[kCGImagePropertyExifDictionary] as? NSDictionary)?[kCGImagePropertyExifUserComment] == nil, "photo metadata stripped")
    let photoReopened = try XauXatExpressionLibrary(directory: root, key: key)
    try check(photoReopened.items.last?.id == photoSticker.id, "photo sticker survives relaunch")
    let count = lib.items.count
    var remoteRejected = false
    do { try await lib.importFile(URL(string: "https://example.invalid/sticker.png")!, kind: .sticker) }
    catch { remoteRejected = true }
    try check(remoteRejected && lib.items.count == count, "remote URL rejected without import")
    let oversized = root.appendingPathComponent("large.png")
    FileManager.default.createFile(atPath: oversized.path, contents: nil)
    let handle = try FileHandle(forWritingTo: oversized)
    try handle.truncate(atOffset: UInt64(XauXatExpressionLibrary.maxInputBytes + 1))
    try handle.close()
    var largeRejected = false
    do { try await lib.importFile(oversized, kind: .sticker) } catch { largeRejected = true }
    try check(largeRejected && lib.items.count == count, "oversized file rejected")
    let cancelled = Task { try await lib.importFile(imported, kind: .sticker) }
    cancelled.cancel()
    var cancellationRejected = false
    do { try await cancelled.value } catch { cancellationRejected = true }
    try check(cancellationRejected && lib.items.count == count, "cancelled import not committed")
    let cancelledPhoto = Task { try await lib.importStickerPhoto(tagged as Data) }
    cancelledPhoto.cancel()
    var photoCancellationRejected = false
    do { try await cancelledPhoto.value } catch { photoCancellationRejected = true }
    try check(photoCancellationRejected && lib.items.count == count, "cancelled photo import not committed")
    let longURL = root.appendingPathComponent("long.caf")
    do {
        let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 128000)!
        buffer.frameLength = 128000
        buffer.floatChannelData![0].initialize(repeating: 0, count: 128000)
        let file = try AVAudioFile(forWriting: longURL, settings: format.settings)
        try file.write(from: buffer)
    }
    var longRejected = false
    do { try await lib.importFile(longURL, kind: .sound) } catch { longRejected = true }
    try check(longRejected && lib.items.count == count, "long sound rejected")
    let other = try XauXatExpressionLibrary(directory: root.appendingPathComponent("other-profile"), key: Data(repeating: 22, count: 32))
    var crossProfileRejected = false
    do { _ = try other.data(for: first) } catch { crossProfileRejected = true }
    try check(crossProfileRejected, "profile isolation")
    try lib.remove(first)
    try check(!FileManager.default.fileExists(atPath: asset.path), "removed media deleted")
    var deletedRejected = false
    do { _ = try lib.data(for: first) } catch { deletedRejected = true }
    try check(deletedRejected, "deleted entry rejected")
    try lib.addStickerToFavorites(UIImage(data: pixels)!)
    let favoritesCount = lib.items.count
    try lib.addStickerToFavorites(UIImage(data: pixels)!)
    try check(lib.items.count == favoritesCount && lib.items.contains(where: { $0.favorite }), "received favorite deduplicated")
    try check(XauXatExpressionLibrary.isStickerFilename("sticker_\(UUID().uuidString).png"), "sticker filename recognized")
    try check(!XauXatExpressionLibrary.isStickerFilename("sticker_not-a-uuid.png") && !XauXatExpressionLibrary.isStickerFilename("../sticker_\(UUID().uuidString).png"), "ordinary filenames not treated as stickers")
    let audioLibrary = try XauXatExpressionLibrary(
        directory: root.appendingPathComponent("audio-favorites"), key: Data(repeating: 31, count: 32)
    )
    try audioLibrary.seedIfNeeded()
    let tone = audioLibrary.items.first { $0.kind == .sound }!
    let originalAudio = try audioLibrary.data(for: tone)
    let audioURL = root.appendingPathComponent("voice.m4a")
    try originalAudio.write(to: audioURL)
    let (favoriteAudio, seconds, sourceHash) = try XauXatExpressionLibrary.prepareFavoriteSound(audioURL, decrypt: nil)
    try audioLibrary.addSoundToFavorites(favoriteAudio, duration: seconds, sourceHash: sourceHash)
    let afterSave = audioLibrary.items.count
    let (_, _, decryptedHash) = try XauXatExpressionLibrary.prepareFavoriteSound(audioURL, decrypt: { originalAudio })
    try audioLibrary.addSoundToFavorites(favoriteAudio, duration: seconds, sourceHash: decryptedHash)
    let restored = try XauXatExpressionLibrary(
        directory: root.appendingPathComponent("audio-favorites"), key: Data(repeating: 31, count: 32)
    )
    try check(sourceHash == decryptedHash && restored.items.count == afterSave
        && restored.items.filter { $0.kind == .sound && $0.favorite }.count == 1,
        "audio favorites deduplicate and persist across reopening")

    // Stickers as they are stored and sent. A camera photo is Display P3.
    func described(_ data: Data) -> (type: String, width: Int, height: Int, depth: Int, alpha: Bool)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let type = CGImageSourceGetType(source),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              let depth = properties[kCGImagePropertyDepth] as? Int else { return nil }
        return (type as String, width, height, depth, properties[kCGImagePropertyHasAlpha] as? Bool == true)
    }
    func cameraPhoto(_ side: Int, clearCorners: Bool = false, grain: Int? = nil) -> CGImage {
        let space = CGColorSpace(name: CGColorSpace.displayP3)!
        let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        if clearCorners { context.addEllipse(in: CGRect(x: 0, y: 0, width: side, height: side)); context.clip() }
        var state: UInt64 = 77
        let block = grain ?? max(2, side / 170)
        for y in stride(from: 0, to: side, by: block) {
            for x in stride(from: 0, to: side, by: block) {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                let shade = CGFloat(state >> 40 & 0xFF) / 255
                context.setFillColor(CGColor(colorSpace: space, components: [shade, 1 - shade * 0.6, CGFloat(x) / CGFloat(side), 1])!)
                context.fill(CGRect(x: x, y: y, width: block, height: block))
            }
        }
        return context.makeImage()!
    }
    let limit = XauXatExpressionLibrary.maxStickerBytes
    try lib.importCroppedSticker(UIImage(cgImage: cameraPhoto(2000)))
    let cropped = lib.items.last!
    let croppedData = try lib.data(for: cropped)
    let croppedFile = described(croppedData)
    try check(croppedFile?.type == UTType.png.identifier, "cropped photo stored as PNG")
    try check(croppedFile?.depth == 8, "cropped photo stored at 8 bits a channel")
    try check(croppedFile?.alpha == false, "solid photo stored without an alpha channel")
    try check(croppedData.count <= limit, "cropped photo stored within the size of a message image")
    try check(croppedFile.map { $0.width == $0.height && $0.width <= 512 && $0.width >= 256 } == true, "cropped photo keeps its shape and a sticker's size")
    let cutoutSource = UIImage(cgImage: cameraPhoto(1200, clearCorners: true)).pngData()!
    let cutout = try XauXatExpressionLibrary.normalizeSticker(cutoutSource)
    let cutoutFile = described(cutout)
    try check(cutoutFile?.depth == 8 && cutoutFile?.alpha == true && cutout.count <= limit, "cut-out keeps transparency at 8 bits within the limit")
    let small = try XauXatExpressionLibrary.normalizeSticker(pixels)
    try check(described(small).map { $0.width == 256 && $0.height == 256 && $0.alpha } == true, "small sticker is not enlarged")
    try check(XauXatExpressionLibrary.isStickerFile(croppedData, maxBytes: limit)
              && !XauXatExpressionLibrary.isStickerFile(croppedData, maxBytes: croppedData.count - 1)
              && !XauXatExpressionLibrary.isStickerFile(tagged as Data, maxBytes: limit), "only a PNG within the limit is sent as stored")

    var previews = 0
    let preview: (UIImage) async -> String? = { _ in previews += 1; return "data:image/png;base64,PREVIEW\(previews)" }
    let firstSend = try await lib.stickerMessage(for: cropped, stored: croppedData, maxBytes: limit, preview: preview)
    try check(firstSend.png == croppedData && previews == 1, "sticker sent as it is stored")
    let secondSend = try await lib.stickerMessage(for: cropped, stored: croppedData, maxBytes: limit, preview: preview)
    try check(secondSend.png == croppedData && secondSend.preview == firstSend.preview && previews == 1, "sending a sticker again does no image work")
    let relaunched = try XauXatExpressionLibrary(directory: root, key: key)
    let afterRelaunch = try await relaunched.stickerMessage(for: cropped, stored: croppedData, maxBytes: limit, preview: preview)
    try check(afterRelaunch.preview == firstSend.preview && previews == 1, "sticker message survives relaunch")
    let saved = root.appendingPathComponent(cropped.id.uuidString + ".message.sealed")
    let savedBytes = try Data(contentsOf: saved)
    try check(savedBytes.range(of: Data("PREVIEW".utf8)) == nil && savedBytes.count < 1024, "saved sticker message is sealed and holds no second copy")
    var damaged = savedBytes
    damaged[damaged.count / 2] ^= 0x80
    try damaged.write(to: saved)
    let rebuilt = try await lib.stickerMessage(for: cropped, stored: croppedData, maxBytes: limit, preview: preview)
    try check(rebuilt.png == croppedData && previews == 2, "damaged sticker message is made again")
    // Another sticker's saved message must not open for this one.
    try lib.importCroppedSticker(UIImage(cgImage: cameraPhoto(600)))
    let neighbour = lib.items.last!
    let neighbourData = try lib.data(for: neighbour)
    try Data(contentsOf: saved).write(to: root.appendingPathComponent(neighbour.id.uuidString + ".message.sealed"))
    let unswapped = try await lib.stickerMessage(for: neighbour, stored: neighbourData, maxBytes: limit, preview: preview)
    try check(unswapped.png == neighbourData && previews == 3, "swapped sticker message rejected")

    // A sticker stored by an earlier build can be larger than a message image.
    // Build 377 drew stickers with the renderer's extended range: 16 bits a channel.
    let extended = UIGraphicsImageRendererFormat()
    extended.scale = 1
    extended.preferredRange = .extended
    let earlier = UIGraphicsImageRenderer(size: CGSize(width: 512, height: 512), format: extended).image { _ in
        UIImage(cgImage: cameraPhoto(512, grain: 1)).draw(in: CGRect(x: 0, y: 0, width: 512, height: 512))
    }.pngData()!
    try check(described(earlier)?.depth == 16 && earlier.count > limit, "earlier sticker fixture is 16 bits a channel and larger than a message image")
    let fitted = try await lib.stickerMessage(for: neighbour, stored: earlier, maxBytes: limit, preview: preview)
    try check(fitted.png.count <= limit && described(fitted.png)?.type == UTType.png.identifier && described(fitted.png)?.depth == 8,
              "earlier sticker fitted when sent")
    let fittedAgain = try await lib.stickerMessage(for: neighbour, stored: earlier, maxBytes: limit, preview: preview)
    try check(fittedAgain.png == fitted.png && previews == 4, "earlier sticker fitted once")
    try check(try lib.data(for: neighbour) == neighbourData, "stored sticker left as it is")
    let outgoing = XauXatExpressionLibrary.sentStickerBytes
    let tighter = try await lib.stickerMessage(for: cropped, stored: croppedData, maxBytes: outgoing, preview: preview)
    print("Cropped sticker: \(croppedData.count) -> \(tighter.png.count) bytes")
    try check(tighter.png.count < croppedData.count && outgoing == 96 * 1024, "smaller outgoing photo sticker")
    try check(try lib.data(for: cropped) == croppedData, "keep unmodified sticker in library")
    try check(tighter.png.count <= outgoing && previews == 5, "a smaller message limit is respected")
    let usual = try await lib.stickerMessage(for: cropped, stored: croppedData, maxBytes: limit, preview: preview)
    try check(usual.png == croppedData && previews == 6, "a message saved for another limit is not reused")
    let own = try await lib.stickerMessage(for: neighbour, stored: neighbourData, maxBytes: limit, preview: preview)
    try check(own.png == neighbourData && previews == 7, "a message saved from other data is not reused")

    // A sticker removed while its preview is being made leaves nothing behind.
    try lib.importCroppedSticker(UIImage(cgImage: cameraPhoto(700)))
    let leaving = lib.items.last!
    let leavingData = try lib.data(for: leaving)
    _ = try await lib.stickerMessage(for: leaving, stored: leavingData, maxBytes: limit) { _ in
        try? lib.remove(leaving)
        return "data:image/png;base64,LEAVING"
    }
    try check(!lib.items.contains { $0.id == leaving.id }
              && !FileManager.default.fileExists(atPath: root.appendingPathComponent(leaving.id.uuidString + ".message.sealed").path)
              && !FileManager.default.fileExists(atPath: root.appendingPathComponent(leaving.id.uuidString + ".sealed").path),
              "sticker removed during a send leaves no file")

    try lib.remove(cropped)
    try check(!FileManager.default.fileExists(atPath: saved.path), "removed sticker's message deleted")
    var removedRejected = false
    do { _ = try await lib.stickerMessage(for: cropped, stored: croppedData, maxBytes: limit, preview: preview) } catch { removedRejected = true }
    try check(removedRejected && previews == 7, "removed sticker is not sent")
    var soundRejected = false
    do { _ = try await lib.stickerMessage(for: audio, stored: croppedData, maxBytes: limit, preview: preview) } catch { soundRejected = true }
    try check(soundRejected, "a sound is not sent as a sticker")
    return checks
}
