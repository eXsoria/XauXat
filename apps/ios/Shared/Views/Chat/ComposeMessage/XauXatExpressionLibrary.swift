import Foundation
import SwiftUI
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import AVFoundation
#if canImport(XauXatCore)
import XauXatCore
#endif

enum XauXatExpressionKind: String, Codable, CaseIterable {
    case sticker, sound
}

struct XauXatExpression: Identifiable, Codable, Equatable {
    let id: UUID
    let kind: XauXatExpressionKind
    let title: String
    let builtin: Bool
    let duration: Int
    var favorite: Bool = false
    var lastUsed: Date? = nil
    var contentHash: String? = nil
    var sourceHash: String? = nil
}

/// What a sticker message carries: the PNG file and its inline preview.
struct XauXatStickerMessage {
    let png: Data
    let preview: String
}

/// A sticker message kept beside its sticker. `png` is absent when the
/// stored sticker is itself the file that is sent.
private struct SavedStickerMessage: Codable {
    let preview: String
    let png: Data?
    // SHA-256 of the stored sticker this was made from.
    let source: String
}

enum XauXatExpressionError: LocalizedError {
    case invalidFile, tooLarge, tooLong, libraryFull, unavailable

    var errorDescription: String? {
        switch self {
        case .invalidFile: return NSLocalizedString("Choose a PNG, JPEG or WebP image, or an M4A, MP3, WAV, AIFF or CAF sound.", comment: "expression import")
        case .tooLarge: return NSLocalizedString("Choose a file smaller than 10 MB.", comment: "expression import")
        case .tooLong: return NSLocalizedString("Soundboard clips must be 15 seconds or shorter.", comment: "expression import")
        case .libraryFull: return NSLocalizedString("This pack is full. Remove an item before importing another.", comment: "expression import")
        case .unavailable: return NSLocalizedString("The local pack could not be opened. Nothing was sent.", comment: "expression library")
        }
    }
}

/// This library has no network dependency. Even titles and favorites are sealed
/// with a device-only key belonging to one profile in one storage scope.
@MainActor
final class XauXatExpressionLibrary: ObservableObject {
    nonisolated static let maxInputBytes = 10 * 1024 * 1024
    nonisolated static let maxItems = 100
    nonisolated static let maxSoundSeconds = 15.0
    // Retain the library master. Only the cached, outgoing PNG is reduced.
    nonisolated static let sentStickerBytes = 96 * 1024
    nonisolated static let maxStickerBytes = 255 * 1024
    /// Raise this when the preview or the fitting of a sent sticker changes, so that
    /// messages saved by the earlier way are made again.
    nonisolated static let stickerMessageVersion = 1
    @Published private(set) var items: [XauXatExpression] = []
    private let directory: URL
    private let key: SymmetricKey
    private let keyFingerprint: Data
    private final class WeakLibrary {
        weak var value: XauXatExpressionLibrary?
        init(_ value: XauXatExpressionLibrary) { self.value = value }
    }
    private static var openLibraries: [String: WeakLibrary] = [:]
    private var manifest: URL { directory.appendingPathComponent("pack.sealed") }

    init(directory: URL, key: Data) throws {
        guard key.count == 32, directory.isFileURL else { throw XauXatExpressionError.unavailable }
        self.directory = directory
        self.key = SymmetricKey(data: key)
        keyFingerprint = Data(SHA256.hash(data: key))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                              attributes: [.protectionKey: FileProtectionType.complete])
        try excludeBackup(directory)
        if FileManager.default.fileExists(atPath: manifest.path) {
            let data = try open(Data(contentsOf: manifest), context: "manifest")
            items = try JSONDecoder().decode([XauXatExpression].self, from: data)
            guard items.count <= Self.maxItems, Set(items.map(\.id)).count == items.count,
                  items.allSatisfy({ $0.title.count <= 80 && $0.duration >= 0 && $0.duration <= 15 }) else {
                throw XauXatExpressionError.unavailable
            }
        }
    }

#if canImport(XauXatCore)
    static func forProfile(_ userID: Int64) throws -> XauXatExpressionLibrary {
        let directory = getAppFilesDirectory().appendingPathComponent("expressions-\(userID)", isDirectory: true)
        let exists = FileManager.default.fileExists(atPath: directory.appendingPathComponent("pack.sealed").path)
        guard let key = xauXatExpressionLibraryKey(userID: userID, create: !exists) else {
            throw XauXatExpressionError.unavailable
        }
        openLibraries = openLibraries.filter { $0.value.value != nil }
        if let existing = openLibraries[directory.path]?.value,
           existing.keyFingerprint == Data(SHA256.hash(data: key)) { return existing }
        let library = try XauXatExpressionLibrary(directory: directory, key: key)
        openLibraries[directory.path] = WeakLibrary(library)
        return library
    }
#endif

    func seedIfNeeded() throws {
        guard !FileManager.default.fileExists(atPath: manifest.path) else { return }
        let original = items
        do {
            for emoji in ["👍", "😂", "❤️", "🎉", "👀", "🔥"] {
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                format.opaque = false
                let image = UIGraphicsImageRenderer(size: CGSize(width: 256, height: 256), format: format).image { _ in
                    let text = emoji as NSString
                    let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 190)]
                    let size = text.size(withAttributes: attributes)
                    text.draw(at: CGPoint(x: (256 - size.width) / 2, y: (256 - size.height) / 2), withAttributes: attributes)
                }
                guard let data = image.pngData() else { throw XauXatExpressionError.invalidFile }
                try append(try Self.normalizeSticker(data), kind: .sticker, title: emoji, builtin: true)
            }
            for (title, notes) in [("Pop", [740.0]), ("Ta-da", [523.25, 659.25, 783.99]), ("Boing", [180.0, 360.0, 240.0])] {
                let url = try Self.writeTone(notes)
                defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
                let (data, duration) = try Self.readSound(url)
                try append(data, kind: .sound, title: title, builtin: true, duration: duration)
            }
            try persist(items)
        } catch {
            for item in items where !original.contains(item) { try? FileManager.default.removeItem(at: assetURL(item)) }
            items = original
            throw error
        }
    }

    /// Import only explicit local files, never URL/playlist references. Rebuild
    /// the media from pixels/PCM rather than retaining source tags or filenames.
    func importFile(_ url: URL, kind: XauXatExpressionKind) async throws {
        guard items.count < Self.maxItems else { throw XauXatExpressionError.libraryFull }
        let normalized = try await Task.detached(priority: .userInitiated) {
            guard url.isFileURL else { throw XauXatExpressionError.invalidFile }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true else { throw XauXatExpressionError.invalidFile }
            guard let size = values.fileSize, size > 0, size <= Self.maxInputBytes else { throw XauXatExpressionError.tooLarge }
            let ext = url.pathExtension.lowercased()
            switch kind {
            case .sticker:
                guard ["png", "jpg", "jpeg", "webp"].contains(ext) else { throw XauXatExpressionError.invalidFile }
                let data = try Data(contentsOf: url)
                guard data.count <= Self.maxInputBytes else { throw XauXatExpressionError.tooLarge }
                return (try Self.normalizeSticker(data), 0)
            case .sound:
                guard ["m4a", "mp3", "wav", "aif", "aiff", "caf"].contains(ext) else { throw XauXatExpressionError.invalidFile }
                return try Self.readSound(url)
            }
        }.value
        try Task.checkCancellation()
        try saveImport(normalized.0, kind: kind, title: String(url.deletingPathExtension().lastPathComponent.prefix(80)), duration: normalized.1)
    }

    func importSticker(_ data: Data) async throws {
        guard items.count < Self.maxItems else { throw XauXatExpressionError.libraryFull }
        guard !data.isEmpty, data.count <= Self.maxInputBytes else { throw XauXatExpressionError.tooLarge }
        let normalized = try await Task.detached(priority: .userInitiated) {
            try Self.normalizeSticker(data)
        }.value
        try Task.checkCancellation()
        try saveImport(normalized, kind: .sticker, title: NSLocalizedString("Sticker", comment: "sticker imported from Photos"), duration: 0)
    }

    private func saveImport(_ data: Data, kind: XauXatExpressionKind, title: String, duration: Int) throws {
        // Another import may have completed while this task decoded the file.
        guard items.count < Self.maxItems else { throw XauXatExpressionError.libraryFull }
        try append(data, kind: kind, title: title, duration: duration)
        do { try persist(items) } catch {
            if let item = items.last { try? FileManager.default.removeItem(at: assetURL(item)); items.removeLast() }
            throw error
        }
    }

    /// Photos may supply HEIC as well as PNG/JPEG. Decode the selected image
    /// directly, retaining the same size limits, metadata removal and encryption.
    func importStickerPhoto(_ data: Data) async throws {
        try Task.checkCancellation()
        guard items.count < Self.maxItems else { throw XauXatExpressionError.libraryFull }
        guard !data.isEmpty else { throw XauXatExpressionError.invalidFile }
        guard data.count <= Self.maxInputBytes else { throw XauXatExpressionError.tooLarge }
        let normalized = try await Task.detached(priority: .userInitiated) {
            try Self.normalizeSticker(data)
        }.value
        try Task.checkCancellation()
        guard items.count < Self.maxItems else { throw XauXatExpressionError.libraryFull }
        try append(normalized, kind: .sticker, title: NSLocalizedString("Sticker", comment: "photo sticker"))
        do { try persist(items) } catch {
            if let item = items.last { try? FileManager.default.removeItem(at: assetURL(item)); items.removeLast() }
            throw error
        }
    }

    func importCroppedSticker(_ image: UIImage) throws {
        try saveImport(Self.normalizeSticker(image), kind: .sticker,
                       title: NSLocalizedString("Sticker", comment: "photo sticker"), duration: 0)
    }

    func data(for item: XauXatExpression) throws -> Data {
        guard items.contains(where: { $0.id == item.id && $0.kind == item.kind }) else { throw XauXatExpressionError.unavailable }
        return try open(Data(contentsOf: assetURL(item)), context: item.id.uuidString)
    }

    func addStickerToFavorites(_ image: UIImage) throws {
        let data = try Self.normalizeSticker(image)
        try addToFavorites(data, kind: .sticker, title: NSLocalizedString("Sticker", comment: "received sticker"))
    }

    /// The file and inline preview a sticker is sent as. They are made at its
    /// first send and sealed beside it, so sending it again does no image
    /// work. `stored` is the sticker's own data. A sticker saved by an earlier
    /// build can be larger than a message image; it is fitted here and the
    /// stored sticker is left as it is.
    func stickerMessage(for item: XauXatExpression, stored: Data, maxBytes: Int,
                        preview: (UIImage) async -> String?) async throws -> XauXatStickerMessage {
        guard item.kind == .sticker, items.contains(where: { $0.id == item.id && $0.kind == .sticker }) else {
            throw XauXatExpressionError.unavailable
        }
        // A saved message opens only for the sticker, the byte limit and the way of
        // making it that it was saved under, and is used only for the same stored data.
        let context = "\(item.id.uuidString).message.\(Self.stickerMessageVersion).\(maxBytes)"
        let source = SHA256.hash(data: stored).map { String(format: "%02x", $0) }.joined()
        if let sealed = try? Data(contentsOf: messageURL(item)), let data = try? open(sealed, context: context),
           let saved = try? JSONDecoder().decode(SavedStickerMessage.self, from: data),
           saved.source == source, !saved.preview.isEmpty, (saved.png ?? stored).count <= maxBytes {
            return XauXatStickerMessage(png: saved.png ?? stored, preview: saved.preview)
        }
        let fits = Self.isStickerFile(stored, maxBytes: maxBytes)
        let png = fits ? stored : try await Task.detached(priority: .userInitiated) {
            try Self.normalizeSticker(stored, maxBytes: maxBytes)
        }.value
        guard let image = UIImage(data: png), let preview = await preview(image) else { throw XauXatExpressionError.unavailable }
        // The sticker may have been removed while its preview was made.
        if items.contains(where: { $0.id == item.id }),
           let data = try? JSONEncoder().encode(SavedStickerMessage(preview: preview, png: fits ? nil : png, source: source)) {
            try? write(data, to: messageURL(item), context: context)
        }
        return XauXatStickerMessage(png: png, preview: preview)
    }

    func addSoundToFavorites(_ data: Data, duration: Int, sourceHash: String) throws {
        try addToFavorites(data, kind: .sound, title: NSLocalizedString("Audio sticker", comment: "saved from a voice message"), duration: duration, sourceHash: sourceHash)
    }

    private func addToFavorites(_ data: Data, kind: XauXatExpressionKind, title: String, duration: Int = 0, sourceHash: String? = nil) throws {
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if let index = items.firstIndex(where: {
            $0.kind == kind && ($0.contentHash == hash || (sourceHash != nil && $0.sourceHash == sourceHash))
        }) {
            var updated = items
            updated[index].favorite = true
            if let sourceHash { updated[index].sourceHash = sourceHash }
            try persist(updated)
            items = updated
            return
        }
        guard items.count < Self.maxItems else { throw XauXatExpressionError.libraryFull }
        try append(data, kind: kind, title: title, duration: duration, sourceHash: sourceHash)
        var updated = items
        updated[updated.count - 1].favorite = true
        do { try persist(updated); items = updated }
        catch {
            if let item = items.last { try? FileManager.default.removeItem(at: assetURL(item)); items.removeLast() }
            throw error
        }
    }

    nonisolated static func isStickerFilename(_ name: String) -> Bool {
        guard name.hasPrefix("sticker_"), name.hasSuffix(".png") else { return false }
        return UUID(uuidString: String(name.dropFirst(8).dropLast(4))) != nil
    }

    func toggleFavorite(_ item: XauXatExpression) throws {
        var updated = items
        guard let i = updated.firstIndex(where: { $0.id == item.id }) else { return }
        updated[i].favorite.toggle()
        try persist(updated)
        items = updated
    }

    func markUsed(_ item: XauXatExpression) throws {
        var updated = items
        guard let i = updated.firstIndex(where: { $0.id == item.id }) else { return }
        updated[i].lastUsed = Date()
        try persist(updated)
        items = updated
    }

    func remove(_ item: XauXatExpression) throws {
        let updated = items.filter { $0.id != item.id }
        try persist(updated)
        items = updated
        // Most stickers have no saved message; any other failure to delete one is reported.
        var failure: Error?
        do { try FileManager.default.removeItem(at: messageURL(item)) }
        catch CocoaError.fileNoSuchFile {}
        catch { failure = error }
        try FileManager.default.removeItem(at: assetURL(item))
        if let failure { throw failure }
    }

    private func append(_ data: Data, kind: XauXatExpressionKind, title: String, builtin: Bool = false, duration: Int = 0, sourceHash: String? = nil) throws {
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let item = XauXatExpression(id: UUID(), kind: kind, title: title, builtin: builtin, duration: duration, contentHash: hash, sourceHash: sourceHash)
        try write(data, to: assetURL(item), context: item.id.uuidString)
        items.append(item)
    }

    private func assetURL(_ item: XauXatExpression) -> URL {
        directory.appendingPathComponent(item.id.uuidString + ".sealed")
    }

    private func messageURL(_ item: XauXatExpression) -> URL {
        directory.appendingPathComponent(item.id.uuidString + ".message.sealed")
    }

    private func persist(_ items: [XauXatExpression]) throws {
        try write(JSONEncoder().encode(items), to: manifest, context: "manifest")
    }

    private func write(_ data: Data, to url: URL, context: String) throws {
        let sealed = try AES.GCM.seal(data, using: key, authenticating: Data(context.utf8))
        guard let bytes = sealed.combined else { throw XauXatExpressionError.unavailable }
        try bytes.write(to: url, options: [.atomic, .completeFileProtection])
        try excludeBackup(url)
    }

    private func open(_ data: Data, context: String) throws -> Data {
        try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key, authenticating: Data(context.utf8))
    }

    private func excludeBackup(_ url: URL) throws {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    nonisolated static func stickerPhotoPixels(_ data: Data, maxPixelSize: Int) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 20000, height <= 20000,
              width * height <= 40_000_000,
              let pixels = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
              ] as CFDictionary) else { throw XauXatExpressionError.invalidFile }
        return pixels
    }

    nonisolated static func normalizeSticker(_ data: Data, maxBytes: Int = maxStickerBytes) throws -> Data {
        try stickerPNG(UIImage(cgImage: stickerPhotoPixels(data, maxPixelSize: 512)), maxBytes: maxBytes)
    }

    /// A sticker from a picture that is already decoded, such as a crop.
    nonisolated static func normalizeSticker(_ image: UIImage, maxBytes: Int = maxStickerBytes) throws -> Data {
        let width = image.size.width * image.scale, height = image.size.height * image.scale
        guard width >= 1, height >= 1, width <= 20000, height <= 20000 else { throw XauXatExpressionError.invalidFile }
        return try stickerPNG(image, maxBytes: maxBytes)
    }

    /// Whether data is a sticker that can be sent as it is.
    nonisolated static func isStickerFile(_ data: Data, maxBytes: Int) -> Bool {
        data.count <= maxBytes && data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    }

    /// The picture as a PNG of at most 512 pixels on its longer edge and at
    /// most `maxBytes`. Most stickers fit at 512 pixels. A photograph may
    /// not, and is reduced here, once, instead of each time it is sent.
    private nonisolated static func stickerPNG(_ image: UIImage, maxBytes: Int) throws -> Data {
        let width = image.size.width * image.scale, height = image.size.height * image.scale
        let fit = min(1, 512 / max(width, height))
        var size = CGSize(width: max(1, (width * fit).rounded(.down)), height: max(1, (height * fit).rounded(.down)))
        // Work from a copy no larger than a sticker. A crop of a camera photo
        // has many times the pixels and would be drawn in full at every step.
        let picture = fit < 1 ? UIImage(cgImage: try stickerPixels(image, size: size, opaque: false)) : image
        while true {
            let png = try stickerPNG(picture, size: size)
            if png.count <= maxBytes { return png }
            let ratio = (Double(png.count) / Double(maxBytes)).squareRoot() * 1.02
            let smaller = CGSize(width: max(1, (size.width / ratio).rounded(.down)), height: max(1, (size.height / ratio).rounded(.down)))
            guard smaller.width < size.width || smaller.height < size.height else { throw XauXatExpressionError.invalidFile }
            size = smaller
        }
    }

    /// The picture drawn at `size` pixels, upright, eight bits a channel in
    /// sRGB. Left to choose, the renderer draws a Display P3 photo, which is
    /// every iPhone camera photo, at 16 bits a channel, and its PNG is several
    /// times larger.
    private nonisolated static func stickerPixels(_ image: UIImage, size: CGSize, opaque: Bool) throws -> CGImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = opaque
        format.preferredRange = .standard
        let drawn = UIGraphicsImageRenderer(size: size, format: format).image { context in
            context.cgContext.interpolationQuality = .high
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let pixels = drawn.cgImage else { throw XauXatExpressionError.invalidFile }
        return pixels
    }

    /// The picture drawn at `size` pixels and encoded with no metadata.
    private nonisolated static func stickerPNG(_ image: UIImage, size: CGSize) throws -> Data {
        // UIImage.pngData can add an EXIF dictionary of its own. Encode the
        // newly rendered pixels directly, with no source metadata properties.
        var cleanPixels = try stickerPixels(image, size: size, opaque: false)
        // A picture with no clear pixel needs no alpha channel in its file.
        if !hasClearPixel(cleanPixels) { cleanPixels = try stickerPixels(image, size: size, opaque: true) }
        let png = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else {
            throw XauXatExpressionError.invalidFile
        }
        CGImageDestinationAddImage(destination, cleanPixels, nil)
        guard CGImageDestinationFinalize(destination) else { throw XauXatExpressionError.invalidFile }
        return png as Data
    }

    private nonisolated static func hasClearPixel(_ image: CGImage) -> Bool {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        // Unread pixels keep their alpha channel.
        guard drawn else { return true }
        return stride(from: 3, to: pixels.count, by: 4).contains { pixels[$0] < 255 }
    }

    /// Reading PCM and encoding a fresh AAC stream drops artwork, tags, extra
    /// tracks and source metadata. Bound decoded frames before allocating.
    nonisolated static func readSound(_ url: URL) throws -> (Data, Int) {
        let input = try AVAudioFile(forReading: url)
        let format = input.processingFormat
        let seconds = Double(input.length) / format.sampleRate
        guard seconds.isFinite, seconds > 0, seconds <= maxSoundSeconds else { throw XauXatExpressionError.tooLong }
        guard format.sampleRate >= 8000, format.sampleRate <= 96000,
              format.channelCount > 0, format.channelCount <= 2,
              input.length <= 1_440_000,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(input.length)) else {
            throw XauXatExpressionError.invalidFile
        }
        try input.read(into: buffer)
        let output = try temporaryMediaURL("m4a")
        defer { try? FileManager.default.removeItem(at: output.deletingLastPathComponent()) }
        do {
            let writer = try AVAudioFile(forWriting: output, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: format.channelCount,
                AVEncoderBitRateKey: 64000
            ], commonFormat: format.commonFormat, interleaved: format.isInterleaved)
            try writer.write(from: buffer)
            // AVAudioFile closes and finalizes its container at the end of scope.
        }
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: output.path)
        let data = try Data(contentsOf: output)
        guard data.count <= 512 * 1024 else { throw XauXatExpressionError.tooLarge }
        return (data, max(1, Int(ceil(seconds))))
    }

    nonisolated static func prepareFavoriteSound(_ url: URL, decrypt: (() throws -> Data)?) throws -> (Data, Int, String) {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0 else { throw XauXatExpressionError.invalidFile }
        guard size <= maxInputBytes else { throw XauXatExpressionError.tooLarge }

        let source = try decrypt?() ?? Data(contentsOf: url)
        guard !source.isEmpty, source.count <= maxInputBytes else { throw XauXatExpressionError.invalidFile }
        let hash = SHA256.hash(data: source).map { String(format: "%02x", $0) }.joined()

        let temporary = try temporaryMediaURL("m4a")
        defer { try? FileManager.default.removeItem(at: temporary.deletingLastPathComponent()) }
        try source.write(to: temporary, options: [.atomic, .completeFileProtection])
        let (data, duration) = try readSound(temporary)
        return (data, duration, hash)
    }

    nonisolated private static func writeTone(_ notes: [Double]) throws -> URL {
        let rate = 44100.0
        let count = Int(rate * 0.20) * notes.count
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
        buffer.frameLength = AVAudioFrameCount(count)
        for i in 0..<count {
            let noteLength = Int(rate * 0.20)
            let local = Double(i % noteLength) / Double(noteLength)
            buffer.floatChannelData![0][i] = Float(sin(2 * .pi * notes[i / noteLength] * Double(i) / rate) * sin(.pi * local) * 0.25)
        }
        let url = try temporaryMediaURL("caf")
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
            return url
        } catch {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            throw error
        }
    }

    nonisolated private static func temporaryMediaURL(_ ext: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                              attributes: [.protectionKey: FileProtectionType.complete])
        return directory.appendingPathComponent("audio." + ext)
    }
}
