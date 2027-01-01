//
//  ImageUtils.swift
//  SimpleX (iOS)
//
//  Created by Evgeny on 24/12/2022.
//  Copyright © 2022 SimpleX Chat. All rights reserved.
//

import Foundation
import SwiftUI
import AVKit
import SwiftyGif
import LinkPresentation
import ImageIO

public enum XauXatOneTimePhotoPolicy: Equatable {
    case noSave
    case allowSave
}

public struct XauXatPreparedOneTimePhoto {
    public let file: CryptoFile
    public let privacy: XauXatImagePrivacy
}

private let xauxatOneTimePhotoNoSavePrefix = "xauxat-otv-ns-"
private let xauxatOneTimePhotoAllowSavePrefix = "xauxat-otv-as-"

public func xauxatOneTimePhotoPolicy(_ file: CIFile?) -> XauXatOneTimePhotoPolicy? {
    guard let fileName = file?.fileName.lowercased() else { return nil }
    if fileName.hasPrefix(xauxatOneTimePhotoNoSavePrefix) { return .noSave }
    if fileName.hasPrefix(xauxatOneTimePhotoAllowSavePrefix) { return .allowSave }
    return nil
}

public func xauxatOneTimePhotoPolicy(_ chatItem: ChatItem) -> XauXatOneTimePhotoPolicy? {
    if case let .xauXatImage(_, _, privacy) = chatItem.content.msgContent, privacy.viewOnce {
        return privacy.allowSave ? .allowSave : .noSave
    }
    return xauxatOneTimePhotoPolicy(chatItem.file)
}

private func xauxatPhotoFileName(_ prefix: String, _ ext: String, oneTimeAllowSave: Bool?) -> String {
    let base = generateNewFileName(prefix, ext)
    guard let allowSave = oneTimeAllowSave else { return base }
    return (allowSave ? xauxatOneTimePhotoAllowSavePrefix : xauxatOneTimePhotoNoSavePrefix) + base
}

public func getLoadedFileSource(_ file: CIFile?) -> CryptoFile? {
    if let file = file, file.loaded {
        return file.fileSource
    }
    return nil
}

public func getLoadedImage(_ file: CIFile?) -> UIImage? {
    if let fileSource = getLoadedFileSource(file) {
        let filePath = getAppFilePath(fileSource.filePath)
        do {
            let data = try getFileData(filePath, fileSource.cryptoArgs)
            let img = UIImage(data: data)
            do {
                try img?.setGifFromData(data, levelOfIntegrity: 1.0)
                return img
            } catch {
                return UIImage(data: data)
            }
        } catch {
            return nil
        }
    }
    return nil
}

public func getLoadedXauXatImage(_ chatItem: ChatItem) -> UIImage? {
    guard case .xauXatImage = chatItem.content.msgContent else {
        return getLoadedImage(chatItem.file)
    }

    guard let data = getLoadedXauXatFileData(chatItem) else { return nil }
    let image = UIImage(data: data)
    do {
        try image?.setGifFromData(data, levelOfIntegrity: 1.0)
        return image
    } catch {
        return UIImage(data: data)
    }
}

public func getLoadedXauXatFileData(_ chatItem: ChatItem) -> Data? {
    guard case let .xauXatImage(_, _, privacy) = chatItem.content.msgContent,
          let fileSource = getLoadedFileSource(chatItem.file) else { return nil }

    let storedPath = getAppFilePath(fileSource.filePath)
    var envelopePath = storedPath
    var temporaryPath: URL?
    defer {
        if let temporaryPath { try? FileManager.default.removeItem(at: temporaryPath) }
    }

    do {
        if let localCrypto = fileSource.cryptoArgs {
            let encryptedEnvelope = try readCryptoFile(path: storedPath.path, cryptoArgs: localCrypto)
            let temp = getMigrationTempFilesDirectory().appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: getMigrationTempFilesDirectory(), withIntermediateDirectories: true)
            try encryptedEnvelope.write(to: temp, options: .atomic)
            temporaryPath = temp
            envelopePath = temp
        }
        return try readCryptoFile(path: envelopePath.path, cryptoArgs: privacy.fileCrypto)
    } catch {
        logger.error("Unable to decrypt XauXat protected photo file: \(error.localizedDescription)")
        return nil
    }
}

public func getFileData(_ path: URL, _ cfArgs: CryptoFileArgs?) throws -> Data {
    if let cfArgs = cfArgs {
        return try readCryptoFile(path: path.path, cryptoArgs: cfArgs)
    } else {
        return try Data(contentsOf: path)
    }
}

public func getLoadedVideo(_ file: CIFile?) -> URL? {
    if let fileSource = getLoadedFileSource(file) {
        let filePath = getAppFilePath(fileSource.filePath)
        if FileManager.default.fileExists(atPath: filePath.path) {
            return filePath
        }
    }
    return nil
}

public func saveAnimImage(_ image: UIImage, oneTimeAllowSave: Bool? = nil) -> CryptoFile? {
    let fileName = xauxatPhotoFileName("IMG", "gif", oneTimeAllowSave: oneTimeAllowSave)
    guard let imageData = image.imageData,
          let sanitizedData = xauxatSanitizeAnimatedImageData(imageData) else { return nil }
    return saveFile(sanitizedData, fileName, encrypted: privacyEncryptLocalFilesGroupDefault.get())
}

public func saveXauXatOneTimeAnimImage(_ image: UIImage, allowSave: Bool, pressToView: Bool = false) -> XauXatPreparedOneTimePhoto? {
    guard let imageData = image.imageData,
          let sanitizedData = xauxatSanitizeAnimatedImageData(imageData) else { return nil }
    return saveXauXatProtectedPhotoData(sanitizedData, allowSave: allowSave, pressToView: pressToView)
}

@MainActor
public func xauxatCodeLockedPhotoPreview() -> String? {
    let size = CGSize(width: 400, height: 300)
    let renderer = UIGraphicsImageRenderer(size: size)
    let image = renderer.image { context in
        UIColor(white: 0.08, alpha: 1).setFill()
        context.fill(CGRect(origin: .zero, size: size))
        let configuration = UIImage.SymbolConfiguration(pointSize: 52, weight: .medium)
        guard let lock = UIImage(systemName: "lock.fill", withConfiguration: configuration)?
            .withTintColor(.white, renderingMode: .alwaysOriginal) else { return }
        let origin = CGPoint(x: (size.width - lock.size.width) / 2, y: (size.height - lock.size.height) / 2)
        lock.draw(at: origin)
    }
    return resizeImageToStrSizeSync(image, maxDataSize: 14_000)
}

@MainActor
public func xauxatCodeLockedVideoPreview() -> String? {
    let size = CGSize(width: 400, height: 225)
    let renderer = UIGraphicsImageRenderer(size: size)
    let image = renderer.image { context in
        UIColor(white: 0.08, alpha: 1).setFill()
        context.fill(CGRect(origin: .zero, size: size))
        let configuration = UIImage.SymbolConfiguration(pointSize: 48, weight: .medium)
        guard let lock = UIImage(systemName: "lock.fill", withConfiguration: configuration)?
            .withTintColor(.white, renderingMode: .alwaysOriginal) else { return }
        let origin = CGPoint(x: (size.width - lock.size.width) / 2, y: (size.height - lock.size.height) / 2)
        lock.draw(at: origin)
    }
    return resizeImageToStrSizeSync(image, maxDataSize: 14_000)
}

public func xauxatSanitizeAnimatedImageData(_ data: Data) -> Data? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    let frameCount = CGImageSourceGetCount(source)
    guard frameCount > 0 else { return nil }

    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(output, "com.compuserve.gif" as CFString, frameCount, nil) else { return nil }

    if let sourceProperties = CGImageSourceCopyProperties(source, nil) as? [CFString: Any],
       let gifProperties = sourceProperties[kCGImagePropertyGIFDictionary] as? [CFString: Any],
       let loopCount = gifProperties[kCGImagePropertyGIFLoopCount] {
        CGImageDestinationSetProperties(destination, [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: loopCount]
        ] as CFDictionary)
    }

    let safeFramePropertyKeys = [
        kCGImagePropertyGIFDelayTime,
        kCGImagePropertyGIFUnclampedDelayTime
    ]
    for index in 0..<frameCount {
        guard let frame = CGImageSourceCreateImageAtIndex(source, index, nil) else { return nil }
        var safeGIFProperties: [CFString: Any] = [:]
        if let sourceFrameProperties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
           let gifProperties = sourceFrameProperties[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
            for key in safeFramePropertyKeys {
                safeGIFProperties[key] = gifProperties[key]
            }
        }
        let frameProperties: CFDictionary? = safeGIFProperties.isEmpty
            ? nil
            : [kCGImagePropertyGIFDictionary: safeGIFProperties] as CFDictionary
        CGImageDestinationAddImage(destination, frame, frameProperties)
    }

    return CGImageDestinationFinalize(destination) ? output as Data : nil
}

public func saveImage(_ uiImage: UIImage, oneTimeAllowSave: Bool? = nil) -> CryptoFile? {
    if let (imageDataResized, hasAlpha) = messageImageData(uiImage) {
        let fileName = xauxatPhotoFileName("IMG", hasAlpha ? "png" : "jpg", oneTimeAllowSave: oneTimeAllowSave)
        return saveFile(imageDataResized, fileName, encrypted: privacyEncryptLocalFilesGroupDefault.get())
    }
    return nil
}

public func saveXauXatOneTimeImage(_ image: UIImage, allowSave: Bool, pressToView: Bool = false) -> XauXatPreparedOneTimePhoto? {
    guard let (sanitizedData, _) = messageImageData(image) else { return nil }
    return saveXauXatProtectedPhotoData(sanitizedData, allowSave: allowSave, pressToView: pressToView)
}

/// A picked still image file. For a message it is decoded no larger than it
/// can be sent. Anything else, such as a wallpaper or a profile picture, has
/// its own size limit and keeps every pixel here.
public func pickedImage(from data: Data, forMessage: Bool) -> UIImage? {
    forMessage ? messageImage(from: data) : UIImage(data: data)
}

/// A picked image file decoded for sending in a message, upright and with no
/// more pixels than a message image can carry. A larger file is decoded at
/// no more than twice that size on each edge and then reduced with the same
/// filtering as every other reduction here, so the full bitmap of a very
/// large photo is never held in memory. Nil if the data is not an image.
public func messageImage(from data: Data) -> UIImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
          let height = properties[kCGImagePropertyPixelHeight] as? CGFloat,
          width > 0, height > 0 else { return UIImage(data: data) }
    let pixels = width * height, budget = pixelBudget(maxDataSize: MAX_IMAGE_SIZE)
    // An image within the budget is not resampled at all.
    guard pixels > budget else { return UIImage(data: data) }
    let edge = max(width, height)
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: min(edge, ceil(2 * edge / sqrt(pixels / budget)))
    ]
    guard let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return UIImage(data: data) }
    // Drawing it also detaches the result from the file, which would
    // otherwise be decoded again for the preview and for every encoding.
    return reducedToPixelBudget(decoded, maxDataSize: MAX_IMAGE_SIZE)
}

/// The decoded picture reduced to the pixel budget. It waits in the composer
/// until it is sent, up to ten at a time, so a colour picture is kept at 8
/// bits a channel, which is all a sent file has: Display P3 if the picture
/// is wide-gamut, sRGB otherwise. That is half of what the renderer's wide
/// format holds for a camera photo. The colour space is one of those two
/// and never the file's own profile. A picture that is not RGB goes through
/// the renderer as before.
private func reducedToPixelBudget(_ image: CGImage, maxDataSize: Int64) -> UIImage {
    let pixels = CGFloat(image.width) * CGFloat(image.height), budget = pixelBudget(maxDataSize: maxDataSize)
    guard pixels > budget else { return UIImage(cgImage: image) }
    let ratio = sqrt(pixels / budget)
    let width = max(1, Int(floor(CGFloat(image.width) / ratio))), height = max(1, Int(floor(CGFloat(image.height) / ratio)))
    let opaque: Bool
    switch image.alphaInfo {
    case .none, .noneSkipFirst, .noneSkipLast: opaque = true
    default: opaque = false
    }
    if let source = image.colorSpace, source.model == .rgb,
       let space = CGColorSpace(name: source.isWideGamutRGB ? CGColorSpace.displayP3 : CGColorSpace.sRGB),
       let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                               bitmapInfo: (opaque ? CGImageAlphaInfo.noneSkipLast : .premultipliedLast).rawValue) {
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        if let reduced = context.makeImage() { return UIImage(cgImage: reduced) }
    }
    return withinPixelBudget(UIImage(cgImage: image), maxDataSize: maxDataSize)
}

// The receive and preview limits stay independent of the outgoing file.
private let messagePhotoBytes: Int64 = 160 * 1024

/// A still image as it is sent in a message: a PNG if it has transparency,
/// otherwise a JPEG, within messagePhotoBytes. The image is reduced to the pixel
/// budget before anything looks at its pixels, so a transparency check and
/// every encoding work on at most about 4 megapixels.
public func messageImageData(_ image: UIImage) -> (data: Data, hasAlpha: Bool)? {
    let base = withinPixelBudget(image, maxDataSize: MAX_IMAGE_SIZE)
    let hasAlpha = imageHasAlpha(base)
    guard let data = resizeImageToDataSize(base, maxDataSize: messagePhotoBytes, hasAlpha: hasAlpha, lowestQuality: lowestJPEGQuality) else { return nil }
    return (data, hasAlpha)
}

public func saveXauXatProtectedPhotoData(_ data: Data, allowSave: Bool, pressToView: Bool = false) -> XauXatPreparedOneTimePhoto? {
    let fileName = generateNewFileName("photo", "xauxat")
    let path = getAppFilePath(fileName)
    do {
        let cryptoArgs = try writeCryptoFile(path: path.path, data: data)
        _ = excludeFromSystemBackup(path)
        return XauXatPreparedOneTimePhoto(
            file: CryptoFile.plain(fileName),
            privacy: XauXatImagePrivacy(pressToView: pressToView, allowSave: allowSave, fileCrypto: cryptoArgs)
        )
    } catch {
        logger.error("Unable to encrypt XauXat one-time photo: \(error.localizedDescription)")
        try? FileManager.default.removeItem(at: path)
        return nil
    }
}

public func cropToSquare(_ image: UIImage) -> UIImage {
    let size = image.size
    let side = min(size.width, size.height)
    let newSize = CGSize(width: side, height: side)
    var origin = CGPoint.zero
    if size.width > side {
        origin.x -= (size.width - side) / 2
    } else if size.height > side {
        origin.y -= (size.height - side) / 2
    }
    return resizeImage(image, newBounds: CGRect(origin: .zero, size: newSize), drawIn: CGRect(origin: origin, size: size), hasAlpha: imageHasAlpha(image))
}

/// JPEG quality for an image that fits its size limit without help, and the
/// lowest quality a message image is given before it gives up pixels instead.
/// At the same file size, a detailed photo or a screenshot of text keeps more
/// of what a viewer sees at 0.6 with more pixels than at 0.85 with fewer.
private let preferredJPEGQuality: CGFloat = 0.85
private let lowestJPEGQuality: CGFloat = 0.6

/// A JPEG cannot keep more pixels than this in `maxDataSize` bytes at any
/// quality used here: 16 pixels per byte, about 4.2 megapixels for a message
/// image. A PNG of flat colour could, and is reduced to it all the same, so
/// that no picture is encoded at a size that almost never fits.
private func pixelBudget(maxDataSize: Int64) -> CGFloat { CGFloat(maxDataSize) * 16 }

private func pixelSize(_ image: UIImage) -> CGSize {
    CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
}

/// The image with its pixel dimensions divided by `ratio`.
private func reduceSize(_ image: UIImage, ratio: CGFloat, hasAlpha: Bool) -> UIImage {
    let size = pixelSize(image)
    let bounds = CGRect(x: 0, y: 0, width: max(1, floor(size.width / ratio)), height: max(1, floor(size.height / ratio)))
    return resizeImage(image, newBounds: bounds, drawIn: bounds, hasAlpha: hasAlpha)
}

/// The image, reduced only if it has more pixels than its size limit can carry.
private func withinPixelBudget(_ image: UIImage, maxDataSize: Int64) -> UIImage {
    let size = pixelSize(image)
    let pixels = size.width * size.height, budget = pixelBudget(maxDataSize: maxDataSize)
    guard pixels > budget else { return image }
    return reduceSize(image, ratio: sqrt(pixels / budget), hasAlpha: imageHasAlphaChannel(image))
}

/// The image within `maxDataSize` bytes. A JPEG keeps the preferred quality
/// and gives up pixels unless a lower `lowestQuality` is allowed.
public func resizeImageToDataSize(_ image: UIImage, maxDataSize: Int64, hasAlpha: Bool, lowestQuality: CGFloat = 0.85) -> Data? {
    let data = fitImage(image, maxDataSize: maxDataSize, hasAlpha: hasAlpha, lowestQuality: lowestQuality)
    logger.debug("resizeImageToDataSize final \(data?.count ?? 0)")
    return data
}

/// The largest encoding of the image within `maxDataSize`.
///
/// A PNG can only give up pixels. A JPEG first gives up quality, down to
/// `lowestQuality`, then pixels, and is then encoded at the highest quality
/// that still fits. Each reduction aims at the limit directly from the size
/// of the last encoding, so a large image takes a few passes, none of them at
/// full resolution.
private func fitImage(_ image: UIImage, maxDataSize: Int64, hasAlpha: Bool, lowestQuality: CGFloat) -> Data? {
    var img = withinPixelBudget(image, maxDataSize: maxDataSize)
    func encode(_ quality: CGFloat) -> Data? { hasAlpha ? img.pngData() : img.jpegData(compressionQuality: quality) }
    func fits(_ data: Data) -> Bool { data.count <= maxDataSize }
    /// Reduces the image for an encoding that is `excess` times too large.
    /// False when there are no pixels left to give up.
    func reduce(_ excess: Double) -> Bool {
        let size = pixelSize(img)
        guard size.width > 1 || size.height > 1 else { return false }
        // Slightly more than the size ratio asks for: encodings do not shrink
        // quite as fast as their pixel count.
        img = reduceSize(img, ratio: max(1.02, sqrt(excess) * 1.03), hasAlpha: hasAlpha)
        return true
    }

    /// The last picture that was too large at the quality being fitted, with
    /// its encoded size where one was measured.
    var larger: (image: UIImage, bytes: Int?)?
    /// Gives up pixels until the encoding at `quality` fits.
    func settle(_ first: Data, _ quality: CGFloat) -> Data? {
        var data = first
        while !fits(data) {
            larger = (img, data.count)
            guard reduce(Double(data.count) / Double(maxDataSize)), let next = encode(quality), !next.isEmpty else { return nil }
            data = next
        }
        return regained(data, quality)
    }
    /// A reduction aims from one measurement and can give up more than it had
    /// to. If the result is under nine tenths of the limit, one more reduction
    /// of the larger picture aims again, now from the size that did fit.
    func regained(_ data: Data, _ quality: CGFloat) -> Data {
        guard let from = larger, Double(data.count) < 0.9 * Double(maxDataSize) else { return data }
        let big = pixelSize(from.image), small = pixelSize(img)
        let bigPixels = Double(big.width * big.height), smallPixels = Double(small.width * small.height)
        guard smallPixels > 0, bigPixels > smallPixels else { return data }
        // Between two measured sizes the size follows a power of the pixel
        // count. With one, assume it grows as fast as the pixels do, which
        // never asks for more than fits.
        var power = 1.0
        if let bytes = from.bytes, bytes > data.count {
            power = min(1, log(Double(bytes) / Double(data.count)) / log(bigPixels / smallPixels))
        }
        guard power > 0 else { return data }
        let target = smallPixels * pow(0.96 * Double(maxDataSize) / Double(data.count), 1 / power)
        guard target > smallPixels * 1.04, target < bigPixels else { return data }
        let kept = img
        img = reduceSize(from.image, ratio: CGFloat(sqrt(bigPixels / target)), hasAlpha: hasAlpha)
        guard let encoded = encode(quality), !encoded.isEmpty, fits(encoded) else {
            img = kept
            return data
        }
        return encoded
    }

    guard let data = encode(preferredJPEGQuality), !data.isEmpty else { return nil }
    if fits(data) { return data }
    if hasAlpha || lowestQuality >= preferredJPEGQuality { return settle(data, preferredJPEGQuality) }

    // The lowest quality is a little under half the size of the preferred
    // one. If even that cannot fit, give up pixels before encoding again.
    let expected = Double(data.count) * 0.45 / Double(maxDataSize)
    if expected > 1 {
        larger = (img, nil)
        guard reduce(expected) else { return nil }
    }
    guard let first = encode(lowestQuality), !first.isEmpty, var smallest = settle(first, lowestQuality) else { return nil }
    // The pixels are settled. Spend what is left of the limit on quality.
    var low = lowestQuality, high = preferredJPEGQuality
    for _ in 0..<3 {
        let quality = (low + high) / 2
        guard let candidate = encode(quality), !candidate.isEmpty else { break }
        if fits(candidate) {
            smallest = candidate
            low = quality
        } else {
            high = quality
        }
    }
    return smallest
}

/// A `data:` URL of the image within `maxDataSize` characters. Previews and
/// profile images keep the preferred quality and give up pixels only.
public func resizeImageToStrSizeSync(_ image: UIImage, maxDataSize: Int64) -> String? {
    // Four characters carry three bytes, after the longest prefix used below.
    let maxBytes = max(0, (maxDataSize - 22) / 4 * 3)
    let base = withinPixelBudget(image, maxDataSize: maxBytes)
    let hasAlpha = imageHasAlpha(base)
    guard let data = fitImage(base, maxDataSize: maxBytes, hasAlpha: hasAlpha, lowestQuality: preferredJPEGQuality) else { return nil }
    let str = "data:image/\(hasAlpha ? "png" : "jpg");base64,\(data.base64EncodedString())"
    logger.debug("resizeImageToStrSize final \(str.count)")
    return str
}

public func resizeImageToStrSize(_ image: UIImage, maxDataSize: Int64) async -> String? {
    resizeImageToStrSizeSync(image, maxDataSize: maxDataSize)
}

public func compressImageStr(_ image: UIImage, _ compressionQuality: CGFloat = 0.85, hasAlpha: Bool) -> String? {
//    // Heavy workload to verify if UI gets blocked by the call
//    for i in 0..<100 {
//        print(image.jpegData(compressionQuality: Double(i) / 100)?.count ?? 0, terminator: ", ")
//    }
    let ext = hasAlpha ? "png" : "jpg"
    if let data = hasAlpha ? image.pngData() : image.jpegData(compressionQuality: compressionQuality) {
        return "data:image/\(ext);base64,\(data.base64EncodedString())"
    }
    return nil
}

public func resizeImage(_ image: UIImage, newBounds: CGRect, drawIn: CGRect, hasAlpha: Bool) -> UIImage {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1.0
    format.opaque = !hasAlpha
    return UIGraphicsImageRenderer(bounds: newBounds, format: format).image { _ in
        image.draw(in: drawIn)
    }
}

/// Whether the image stores an alpha channel at all. A photo does not.
private func imageHasAlphaChannel(_ img: UIImage) -> Bool {
    guard let cgImage = img.cgImage else { return false }
    switch cgImage.alphaInfo {
    case .none, .noneSkipFirst, .noneSkipLast: return false
    default: return true
    }
}

public func imageHasAlpha(_ img: UIImage) -> Bool {
    // Without an alpha channel there is nothing to scan.
    if imageHasAlphaChannel(img), let cgImage = img.cgImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)
        if let context = CGContext(data: nil, width: cgImage.width, height: cgImage.height, bitsPerComponent: 8, bytesPerRow: cgImage.width * 4, space: colorSpace, bitmapInfo: bitmapInfo.rawValue) {
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
            if let data = context.data {
                let data = data.assumingMemoryBound(to: UInt8.self)
                let size = cgImage.width * cgImage.height * 4
                var i = 0
                while i < size {
                    if data[i] < 255 { return true }
                    i += 4
                }
            }
        }
    }
    return false
}

/// Reduces image size, while consuming less RAM
///
/// Used by ShareExtension to downsize large images
/// before passing them to regular image processing pipeline
/// to avoid exceeding 120MB memory
///
/// - Parameters:
///   - url: Location of the image data
///   - size: Maximum dimension (width or height)
/// - Returns: Downsampled image or `nil`, if the image can't be located
public func downsampleImage(at url: URL, to size: Int64) -> UIImage? {
    autoreleasepool {
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
            CGImageSourceCreateThumbnailAtIndex(
                    source,
                    0,
                    [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceShouldCacheImmediately: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: String(size) as CFString
                    ] as CFDictionary
                )
            .map { UIImage(cgImage: $0) }
        } else { nil }
    }
}

public func saveFileFromURL(_ url: URL) -> CryptoFile? {
    let encrypted = privacyEncryptLocalFilesGroupDefault.get()
    let savedFile: CryptoFile?
    if url.startAccessingSecurityScopedResource() {
        do {
            let fileName = uniqueCombine(url.lastPathComponent)
            let toPath = getAppFilePath(fileName).path
            if encrypted {
                let cfArgs = try encryptCryptoFile(fromPath: url.path, toPath: toPath)
                savedFile = CryptoFile(filePath: fileName, cryptoArgs: cfArgs)
            } else {
                try FileManager.default.copyItem(atPath: url.path, toPath: toPath)
                savedFile = CryptoFile.plain(fileName)
            }
        } catch {
            logger.error("FileUtils.saveFileFromURL error: \(error.localizedDescription)")
            savedFile = nil
        }
    } else {
        logger.error("FileUtils.saveFileFromURL startAccessingSecurityScopedResource returned false")
        savedFile = nil
    }
    url.stopAccessingSecurityScopedResource()
    return savedFile
}

public func moveTempFileFromURL(_ url: URL) -> CryptoFile? {
    do {
        let encrypted = privacyEncryptLocalFilesGroupDefault.get()
        let fileName = uniqueCombine(url.lastPathComponent)
        let savedFile: CryptoFile?
        if encrypted {
            let cfArgs = try encryptCryptoFile(fromPath: url.path, toPath: getAppFilePath(fileName).path)
            try FileManager.default.removeItem(atPath: url.path)
            savedFile = CryptoFile(filePath: fileName, cryptoArgs: cfArgs)
        } else {
            try FileManager.default.moveItem(at: url, to: getAppFilePath(fileName))
            savedFile = CryptoFile.plain(fileName)
        }
        return savedFile
    } catch {
        logger.error("ImageUtils.moveTempFileFromURL error: \(error.localizedDescription)")
        return nil
    }
}

public func saveWallpaperFile(url: URL) -> String? {
    let destFile = URL(fileURLWithPath: generateNewFileName(getWallpaperDirectory().path + "/" + "wallpaper", "jpg", fullPath: true))
    do {
        try FileManager.default.copyItem(atPath: url.path, toPath: destFile.path)
        return destFile.lastPathComponent
    } catch {
        logger.error("FileUtils.saveWallpaperFile error: \(error.localizedDescription)")
        return nil
    }
}

public func saveWallpaperFile(image: UIImage) -> String? {
    let hasAlpha = imageHasAlpha(image)
    let destFile = URL(fileURLWithPath: generateNewFileName(getWallpaperDirectory().path + "/" + "wallpaper", hasAlpha ? "png" : "jpg", fullPath: true))
    let dataResized = resizeImageToDataSize(image, maxDataSize: 5_000_000, hasAlpha: hasAlpha)
    do {
        try dataResized!.write(to: destFile)
        return destFile.lastPathComponent
    } catch {
        logger.error("FileUtils.saveWallpaperFile error: \(error.localizedDescription)")
        return nil
    }
}

public func removeWallpaperFile(fileName: String? = nil) {
    do {
        try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: getWallpaperDirectory().path), includingPropertiesForKeys: nil, options: []).forEach { url in
            if url.lastPathComponent == fileName {
                try FileManager.default.removeItem(at: url)
            }
        }
    } catch {
        logger.error("FileUtils.removeWallpaperFile error: \(error)")
    }
    if let fileName {
        WallpaperType.cachedImages.removeValue(forKey: fileName)
    }
}

public func removeWallpaperFilesFromTheme(_ theme: ThemeModeOverrides?) {
    if let theme {
        removeWallpaperFile(fileName: theme.light?.wallpaper?.imageFile)
        removeWallpaperFile(fileName: theme.dark?.wallpaper?.imageFile)
    }
}

public func generateNewFileName(_ prefix: String, _ ext: String, fullPath: Bool = false) -> String {
    uniqueCombine("\(prefix)_\(getTimestamp()).\(ext)", fullPath: fullPath)
}

private func uniqueCombine(_ fileName: String, fullPath: Bool = false) -> String {
    func tryCombine(_ fileName: String, _ n: Int) -> String {
        let ns = fileName as NSString
        let name = ns.deletingPathExtension
        let ext = ns.pathExtension
        let suffix = (n == 0) ? "" : "_\(n)"
        let f = ext.isEmpty ? "\(name)\(suffix)" : "\(name)\(suffix).\(ext)"
        return (FileManager.default.fileExists(atPath: fullPath ? f : getAppFilePath(f).path)) ? tryCombine(fileName, n + 1) : f
    }
    return tryCombine(fileName, 0)
}

private var tsFormatter: DateFormatter?

private func getTimestamp() -> String {
    var df: DateFormatter
    if let tsFormatter = tsFormatter {
        df = tsFormatter
    } else {
        df = DateFormatter()
        df.dateFormat = "yyyyMMdd_HHmmss"
        df.locale = Locale(identifier: "US")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        tsFormatter = df
    }
    return df.string(from: Date())
}

public func dropImagePrefix(_ s: String) -> String {
    dropPrefix(dropPrefix(s, "data:image/png;base64,"), "data:image/jpg;base64,")
}

private func dropPrefix(_ s: String, _ prefix: String) -> String {
    s.hasPrefix(prefix) ? String(s.dropFirst(prefix.count)) : s
}

public func makeVideoQualityLower(_ input: URL, outputUrl: URL) async -> Bool {
    let asset: AVURLAsset = AVURLAsset(url: input, options: nil)
    if let s = AVAssetExportSession(asset: asset, presetName: AVAssetExportPreset640x480) {
        s.outputURL = outputUrl
        s.outputFileType = .mp4
        s.metadataItemFilter = AVMetadataItemFilter.forSharing()
        await s.export()
        if let err = s.error {
            logger.error("Failed to export video with error: \(err)")
        }
        return s.status == .completed
    }
    return false
}

extension AVAsset {
    public func generatePreview() -> (UIImage, Int)? {
        let generator = AVAssetImageGenerator(asset: self)
        generator.appliesPreferredTrackTransform = true
        var actualTime = CMTimeMake(value: 0, timescale: 0)
        if let image = try? generator.copyCGImage(at: CMTimeMakeWithSeconds(0.0, preferredTimescale: 1), actualTime: &actualTime) {
            return (UIImage(cgImage: image), Int(duration.seconds))
        }
        return nil
    }
}

extension UIImage {
    public func replaceColor(_ from: UIColor, _ to: UIColor) -> UIImage {
        if let cgImage = cgImage {
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)
            if let context = CGContext(data: nil, width: cgImage.width, height: cgImage.height, bitsPerComponent: 8, bytesPerRow: cgImage.width * 4, space: colorSpace, bitmapInfo: bitmapInfo.rawValue) {
                context.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
                if let data = context.data {
                    var fromAlpha: CGFloat = 0
                    var fromRed: CGFloat = 0
                    var fromGreen: CGFloat = 0
                    var fromBlue: CGFloat = 0
                    var toAlpha: CGFloat = 0
                    var toRed: CGFloat = 0
                    var toGreen: CGFloat = 0
                    var toBlue: CGFloat = 0
                    from.getRed(&fromRed, green: &fromGreen, blue: &fromBlue, alpha: &fromAlpha)
                    to.getRed(&toRed, green: &toGreen, blue: &toBlue, alpha: &toAlpha)
                    let fAlpha = UInt8(UInt8(fromAlpha * 255))
                    let fRed = UInt8(fromRed * 255)
                    let fGreen = UInt8(fromGreen * 255)
                    let fBlue = UInt8(fromBlue * 255)
                    let tAlpha = UInt8(toAlpha * 255)
                    let tRed = UInt8(toRed * 255)
                    let tGreen = UInt8(toGreen * 255)
                    let tBlue = UInt8(toBlue * 255)
                    let data = data.assumingMemoryBound(to: UInt8.self)
                    let size = cgImage.width * cgImage.height * 4
                    var i = 0
                    while i < size {
                        if data[i] == fAlpha && data[i + 1] == fRed && data[i + 2] == fGreen && data[i + 3] == fBlue {
                            data[i + 0] = tAlpha
                            data[i + 1] = tRed
                            data[i + 2] = tGreen
                            data[i + 3] = tBlue
                        }
                        i += 4
                    }
                }
                if let img = context.makeImage() {
                    return UIImage(cgImage: img)
                }
            }
        }
        return self
    }
}

// Max image height/width ratio for chat item display, taller images are cropped
public func heightRatio(_ size: CGSize) -> CGFloat {
    size.width > 0 ? min(size.height / size.width, 2.33) : 1
}

public func imageFromBase64(_ base64Encoded: String?) -> UIImage? {
    if let base64Encoded {
        if let img = imageCache.object(forKey: base64Encoded as NSString) {
            return img
        } else if let data = Data(base64Encoded: dropImagePrefix(base64Encoded)),
            let img = UIImage(data: data) {
            imageCacheQueue.async {
                imageCache.setObject(img, forKey: base64Encoded as NSString)
            }
            return img
        } else {
            return nil
        }
    } else {
        return nil
    }
}

private let imageCacheQueue = DispatchQueue.global(qos: .background)

private var imageCache: NSCache<NSString, UIImage> = {
    var cache = NSCache<NSString, UIImage>()
    cache.countLimit = 1000
    return cache
}()

public func getLinkPreview(url: URL, cb: @escaping (LinkPreview?) -> Void) {
    // Also covers the share extension and delayed compose requests.
    guard XauXatNetworkAgreement.canConnect, privacyLinkPreviewsGroupDefault.get(),
          !privacyLinkPreviewsShowAlertGroupDefault.get(),
          let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
          let host = url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")),
          !host.isEmpty, url.user == nil, url.password == nil,
          !["onion", "simplex.chat", "simplex.im", "simplexonflux.com"].contains(where: {
              host == $0 || host.hasSuffix("." + $0)
          }) else { cb(nil); return }
    logger.debug("getLinkMetadata: fetching URL preview")
    LPMetadataProvider().startFetchingMetadata(for: url){ metadata, error in
        if let e = error {
            logger.error("Error retrieving link metadata: \(e.localizedDescription)")
        }
        if let metadata = metadata,
           let imageProvider = metadata.imageProvider,
           imageProvider.canLoadObject(ofClass: UIImage.self) {
            imageProvider.loadObject(ofClass: UIImage.self){ object, error in
                var linkPreview: LinkPreview? = nil
                if let error = error {
                    logger.error("Couldn't load image preview from link metadata with error: \(error.localizedDescription)")
                } else {
                    if let image = object as? UIImage,
                       let resized = resizeImageToStrSizeSync(image, maxDataSize: 14000),
                       let title = metadata.title,
                       let uri = metadata.originalURL {
                        linkPreview = LinkPreview(uri: uri.absoluteString, title: title, image: resized)
                    }
                }
                cb(linkPreview)
            }
        } else {
            logger.error("Could not load link preview image")
            cb(nil)
        }
    }
}

public func getLinkPreview(for url: URL) async -> LinkPreview? {
    await withCheckedContinuation { cont in
        getLinkPreview(url: url) { cont.resume(returning: $0) }
    }
}

private let squareToCircleRatio = 0.935

private let radiusFactor = (1 - squareToCircleRatio) / 50

@ViewBuilder public func clipProfileImage(_ img: Image, size: CGFloat, radius: Double, blurred: Bool = false) -> some View {
    if radius >= 50 {
        blurredFrame(img, size, blurred).clipShape(Circle())
    } else if radius <= 0 {
        let sz = size * squareToCircleRatio
        blurredFrame(img, sz, blurred).padding((size - sz) / 2)
    } else {
        let sz = size * (squareToCircleRatio + radius * radiusFactor)
        blurredFrame(img, sz, blurred)
        .clipShape(RoundedRectangle(cornerRadius: sz * radius / 100, style: .continuous))
        .padding((size - sz) / 2)
    }
}

@ViewBuilder private func blurredFrame(_ img: Image, _ size: CGFloat, _ blurred: Bool) -> some View {
    let v = img.resizable().frame(width: size, height: size)
    if blurred {
        v.blur(radius: size / 4)
    } else {
        v
    }
}
