import UIKit
import ImageIO
import UniformTypeIdentifiers

// Message images, previews and picked image files, prepared by the production
// functions from pictures generated here. Only the loader checks touch the
// disk: they write their pictures to a temporary folder and remove it.

setvbuf(stdout, nil, _IOLBF, 0)
var failures = 0
func check(_ condition: Bool, _ name: String) {
    print((condition ? "PASS " : "FAIL ") + name)
    if !condition { failures += 1 }
}

// MARK: Pictures

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!

/// The picture stored in another colour space, at 8 or 16 bits a channel.
func stored(_ image: CGImage, in space: CGColorSpace, bits: Int = 8) -> CGImage {
    let info = CGImageAlphaInfo.noneSkipLast.rawValue | (bits == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : 0)
    let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: bits, bytesPerRow: 0, space: space, bitmapInfo: info)!
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return context.makeImage()!
}

/// The app's GIF decoder is not compiled here. Like it, this refuses
/// anything that is not a GIF, which is all the loader asks of it.
extension UIImage {
    func setGifFromData(_ data: Data, levelOfIntegrity: Float) throws {
        struct NotAGIF: Error {}
        guard data.prefix(4) == Data("GIF8".utf8) else { throw NotAGIF() }
    }
}

func bitmap(_ width: Int, _ height: Int, alpha: CGImageAlphaInfo = .noneSkipLast, _ draw: (CGContext) -> Void) -> CGImage {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB, bitmapInfo: alpha.rawValue)!
    draw(context)
    return context.makeImage()!
}

/// A picture with detail at every scale, like foliage or gravel: it does not
/// fit a message at any size near a camera's.
func detailed(_ width: Int, _ height: Int, seed: UInt64 = 7) -> CGImage {
    var pixels = [UInt8](repeating: 255, count: width * height * 4)
    var state = seed
    func next() -> UInt8 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return UInt8(truncatingIfNeeded: state >> 33)
    }
    // Four octaves of blocks, from 32 pixels down to 2.
    var coarse = [[UInt8]]()
    for block in [32, 12, 5, 2] {
        let columns = width / block + 1, rows = height / block + 1
        let cells = (0..<columns * rows * 3).map { _ in next() }
        coarse.append(cells)
        for y in 0..<height {
            for x in 0..<width {
                let cell = ((y / block) * columns + x / block) * 3
                let at = (y * width + x) * 4
                for channel in 0..<3 {
                    let previous = Int(pixels[at + channel]), value = Int(cells[cell + channel])
                    pixels[at + channel] = UInt8(block == 32 ? value : (previous * 3 + value) / 4)
                }
            }
        }
    }
    return pixels.withUnsafeMutableBytes { buffer in
        CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
    }
}

/// A smooth picture that compresses very well.
func smooth(_ width: Int, _ height: Int) -> CGImage {
    bitmap(width, height) { context in
        let colors = [CGColor(red: 0.1, green: 0.3, blue: 0.6, alpha: 1), CGColor(red: 0.9, green: 0.7, blue: 0.4, alpha: 1)] as CFArray
        let gradient = CGGradient(colorsSpace: sRGB, colors: colors, locations: [0, 1])!
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
    }
}

/// Rows of small dark marks on white, like a screenshot of text.
func textLike(_ width: Int, _ height: Int) -> CGImage {
    bitmap(width, height) { context in
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 1))
        var state: UInt64 = 99
        var y = 12
        while y < height - 20 {
            var x = 16
            while x < width - 24 {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                let glyph = Int(state >> 40) % 5
                context.fill(CGRect(x: x, y: y, width: 2, height: 14))
                context.fill(CGRect(x: x, y: y + (glyph * 3), width: 7, height: 2))
                if glyph > 1 { context.fill(CGRect(x: x + 6, y: y + 4, width: 2, height: 9)) }
                x += glyph == 0 ? 20 : 11
            }
            y += 24
        }
    }
}

let red = (r: 230, g: 30, b: 30), green = (r: 30, g: 200, b: 60), blue = (r: 30, g: 60, b: 230), yellow = (r: 240, g: 220, b: 40)
typealias Color = (r: Int, g: Int, b: Int)

/// Four flat quadrants as stored in a file. Top-left red, top-right green,
/// bottom-left blue, bottom-right yellow.
func quadrants(_ width: Int, _ height: Int) -> CGImage {
    bitmap(width, height) { context in
        func fill(_ color: Color, _ x: Int, _ y: Int) {
            context.setFillColor(CGColor(red: CGFloat(color.r) / 255, green: CGFloat(color.g) / 255, blue: CGFloat(color.b) / 255, alpha: 1))
            context.fill(CGRect(x: x, y: y, width: width / 2, height: height / 2))
        }
        // Core Graphics counts rows from the bottom.
        fill(red, 0, height / 2)
        fill(green, width / 2, height / 2)
        fill(blue, 0, 0)
        fill(yellow, width / 2, 0)
    }
}

/// A grayscale gradient, stored with one channel.
func bitmapGray(_ width: Int, _ height: Int) -> CGImage {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
    for band in 0..<64 {
        context.setFillColor(gray: CGFloat(band) / 63, alpha: 1)
        context.fill(CGRect(x: width * band / 64, y: 0, width: width / 64 + 1, height: height))
    }
    return context.makeImage()!
}

/// A disc on a clear background.
func cutout(_ size: Int, detail: Bool = false) -> CGImage {
    bitmap(size, size, alpha: .premultipliedLast) { context in
        context.clear(CGRect(x: 0, y: 0, width: size, height: size))
        let disc = CGRect(x: size / 8, y: size / 8, width: size * 3 / 4, height: size * 3 / 4)
        if detail {
            context.addEllipse(in: disc)
            context.clip()
            context.draw(detailed(size, size, seed: 21), in: CGRect(x: 0, y: 0, width: size, height: size))
        } else {
            context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1))
            context.fillEllipse(in: disc)
        }
    }
}

func file(_ image: CGImage, type: UTType = .jpeg, orientation: Int? = nil, location: Bool = false, quality: Double = 0.9) -> Data {
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
    var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
    if let orientation { properties[kCGImagePropertyOrientation] = orientation }
    if location {
        properties[kCGImagePropertyGPSDictionary] = [kCGImagePropertyGPSLatitude: 38.7223, kCGImagePropertyGPSLatitudeRef: "N", kCGImagePropertyGPSLongitude: 9.1393, kCGImagePropertyGPSLongitudeRef: "W"] as [CFString: Any]
        properties[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFMake: "Fixture", kCGImagePropertyTIFFModel: "Camera 1", kCGImagePropertyTIFFSoftware: "17.4"] as [CFString: Any]
        properties[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifDateTimeOriginal: "2024:03:02 10:11:12", kCGImagePropertyExifLensModel: "Fixture lens"] as [CFString: Any]
    }
    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    precondition(CGImageDestinationFinalize(destination))
    return data as Data
}

// MARK: Reading results

struct Decoded {
    let width: Int, height: Int
    let type: String
    let properties: [CFString: Any]
    let pixels: [UInt8]

    /// Decoded upright, as a viewer shows it.
    init?(_ data: Data) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let type = CGImageSourceGetType(source),
              let image = UIImage(data: data), let stored = image.cgImage else { return nil }
        self.type = type as String
        properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let upright = UIGraphicsImageRenderer(size: image.size, format: format).image { _ in image.draw(at: .zero) }.cgImage!
        let columns = upright.width, rows = upright.height
        var bytes = [UInt8](repeating: 0, count: columns * rows * 4)
        bytes.withUnsafeMutableBytes { buffer in
            let context = CGContext(data: buffer.baseAddress, width: columns, height: rows, bitsPerComponent: 8, bytesPerRow: columns * 4, space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.draw(upright, in: CGRect(x: 0, y: 0, width: columns, height: rows))
        }
        width = columns
        height = rows
        pixels = bytes
    }

    /// The pixel at a position given as fractions from the top-left corner.
    func pixel(_ x: Double, _ y: Double) -> (r: Int, g: Int, b: Int, a: Int) {
        let at = (min(height - 1, Int(Double(height) * y)) * width + min(width - 1, Int(Double(width) * x))) * 4
        return (Int(pixels[at]), Int(pixels[at + 1]), Int(pixels[at + 2]), Int(pixels[at + 3]))
    }

    func shows(_ color: Color, _ x: Double, _ y: Double) -> Bool {
        let found = pixel(x, y)
        return abs(found.r - color.r) < 40 && abs(found.g - color.g) < 40 && abs(found.b - color.b) < 40
    }

    var megapixels: Double { Double(width * height) / 1_000_000 }
}

func pixels(_ image: UIImage) -> (width: Int, height: Int) {
    (Int((image.size.width * image.scale).rounded()), Int((image.size.height * image.scale).rounded()))
}

/// The luminance quantization table of a JPEG. It depends on the encoding
/// quality only: a coarser table has larger entries.
func quantization(_ jpeg: Data) -> [Int]? {
    let bytes = [UInt8](jpeg)
    var at = 2
    while at + 4 <= bytes.count, bytes[at] == 0xFF {
        let marker = bytes[at + 1], length = Int(bytes[at + 2]) << 8 | Int(bytes[at + 3])
        if marker == 0xDB, at + 5 + 64 <= bytes.count, bytes[at + 4] == 0 {
            return bytes[(at + 5)..<(at + 5 + 64)].map(Int.init)
        }
        if marker == 0xDA { return nil }
        at += 2 + length
    }
    return nil
}

func coarseness(_ jpeg: Data) -> Int { quantization(jpeg)?.reduce(0, +) ?? -1 }

func jpegImage(_ image: CGImage) -> UIImage { UIImage(cgImage: image) }

let limit = Int(messagePhotoBytes)
check(limit == 160 * 1024 && limit < MAX_IMAGE_SIZE, "send budget is below the receive limit")
let budget = Double(MAX_IMAGE_SIZE) * 16 / 1_000_000
let reference = jpegImage(detailed(640, 480, seed: 3))
let preferred = coarseness(reference.jpegData(compressionQuality: 0.85)!)
let lowest = coarseness(reference.jpegData(compressionQuality: 0.6)!)
check(preferred > 0 && lowest > preferred, "a lower quality has a coarser quantization table")

// MARK: Message images

do {
    // A camera photo with fine detail everywhere.
    let photo = jpegImage(detailed(4032, 3024))
    let sent = messageImageData(photo)
    let decoded = sent.flatMap { Decoded($0.data) }
    check(sent != nil && decoded != nil, "detailed photo: prepared")
    if let sent, let decoded {
        let old = resizeImageToDataSize(photo, maxDataSize: MAX_IMAGE_SIZE, hasAlpha: false, lowestQuality: 0.6)
        print("Detailed photo: \(old?.count ?? 0) -> \(sent.data.count) bytes")
        check(sent.data.count < (old?.count ?? 0), "detailed photo: smaller than build 379")
        check(sent.data.count <= limit, "detailed photo: within the message image limit")
        check(sent.data.count > limit * 85 / 100, "detailed photo: uses the limit it is given")
        check(!sent.hasAlpha && decoded.type == UTType.jpeg.identifier, "detailed photo: a JPEG")
        check(decoded.megapixels <= budget, "detailed photo: within the pixel budget")
        check(abs(Double(decoded.width) / Double(decoded.height) - 4032.0 / 3024.0) < 0.01, "detailed photo: keeps its proportions")
        let quality = coarseness(sent.data)
        check(quality > preferred, "detailed photo: gives up quality before pixels")
        check(quality <= lowest, "detailed photo: never below the lowest quality")

        // The same photo when only pixels may be given up, as for a wallpaper.
        let pixelsOnly = resizeImageToDataSize(photo, maxDataSize: messagePhotoBytes, hasAlpha: false).flatMap { Decoded($0) }
        check(pixelsOnly != nil, "detailed photo: prepared at the preferred quality only")
        if let pixelsOnly {
            check(decoded.megapixels > pixelsOnly.megapixels * 1.4, "detailed photo: keeps more pixels than at the preferred quality")
        }
    }
}

do {
    // The default of resizeImageToDataSize is the earlier policy.
    let photo = jpegImage(detailed(2000, 1500, seed: 11))
    let data = resizeImageToDataSize(photo, maxDataSize: messagePhotoBytes, hasAlpha: false)
    check(data != nil && data!.count <= limit, "pixels only: within the limit")
    check(data.map(coarseness) == preferred, "pixels only: encoded at the preferred quality")
}

do {
    // Pictures whose encoding shrinks more slowly than their pixel count. A
    // reduction aimed from one measurement gives up more than it has to.
    for (name, picture) in [("text screenshot", textLike(1179, 2556)), ("page of text", textLike(3024, 4032))] {
        let data = resizeImageToDataSize(jpegImage(picture), maxDataSize: messagePhotoBytes, hasAlpha: false)
        check(data != nil && data!.count <= limit, "\(name), pixels only: within the limit")
        check(data != nil && data!.count > limit * 9 / 10, "\(name), pixels only: uses the limit it is given")
        check(data.map(coarseness) == preferred, "\(name), pixels only: still at the preferred quality")
    }
    let page = messageImageData(jpegImage(textLike(3024, 4032)))
    check(page != nil && page!.data.count <= limit && page!.data.count > limit * 9 / 10, "page of text: uses the limit it is given")
}

do {
    // A photo that is easy to compress loses neither pixels in the budget nor quality.
    let photo = jpegImage(smooth(1600, 1200))
    let sent = messageImageData(photo)
    check(sent?.data == photo.jpegData(compressionQuality: 0.85), "small photo: encoded once, at the preferred quality")
    let decoded = sent.flatMap { Decoded($0.data) }
    check(decoded?.width == 1600 && decoded?.height == 1200, "small photo: not resized")
}

do {
    let tiny = jpegImage(smooth(40, 30))
    let decoded = messageImageData(tiny).flatMap { Decoded($0.data) }
    check(decoded?.width == 40 && decoded?.height == 30, "tiny image: not enlarged")
    let dot = messageImageData(jpegImage(smooth(1, 1))).flatMap { Decoded($0.data) }
    check(dot?.width == 1 && dot?.height == 1, "single pixel: prepared")
}

do {
    // A tall screenshot of text: within the pixel budget, too large at the preferred quality.
    let screenshot = jpegImage(textLike(1179, 2556))
    check(screenshot.jpegData(compressionQuality: 0.85)!.count > limit, "text screenshot: does not fit at the preferred quality")
    let sent = messageImageData(screenshot)
    let decoded = sent.flatMap { Decoded($0.data) }
    let pixelsOnly = resizeImageToDataSize(screenshot, maxDataSize: messagePhotoBytes, hasAlpha: false).flatMap { Decoded($0) }
    check(sent != nil && sent!.data.count <= limit, "text screenshot: within the limit")
    if let sent, let decoded, let pixelsOnly {
        check(decoded.width >= pixelsOnly.width, "text screenshot: text is no smaller than at the preferred quality")
        check(coarseness(sent.data) <= lowest, "text screenshot: never below the lowest quality")
        check(abs(Double(decoded.height) / Double(decoded.width) - 2556.0 / 1179.0) < 0.02, "text screenshot: keeps its proportions")
    }
}

do {
    // A photo a little too large at the preferred quality keeps every pixel
    // and as much quality as fits.
    let widths = stride(from: 500, through: 1500, by: 100)
    let near = widths.lazy.map { jpegImage(detailed($0, $0 * 3 / 4, seed: 41)) }.first {
        let size = $0.jpegData(compressionQuality: 0.85)!.count
        return size > limit * 11 / 10 && size < limit * 15 / 10
    }
    check(near != nil, "photo just over the limit: fixture found")
    if let near {
        let sent = messageImageData(near)
        let decoded = sent.flatMap { Decoded($0.data) }
        let size = pixels(near)
        check(sent != nil && sent!.data.count <= limit, "photo just over the limit: within the limit")
        check(decoded?.width == size.width && decoded?.height == size.height, "photo just over the limit: keeps every pixel")
        let quality = sent.map { coarseness($0.data) } ?? -1
        check(quality > preferred && quality < lowest, "photo just over the limit: keeps more than the lowest quality")
    }
}

do {
    // A very wide strip.
    let strip = jpegImage(detailed(12000, 200, seed: 5))
    let decoded = messageImageData(strip).flatMap { Decoded($0.data) }
    check(decoded != nil && decoded!.width > decoded!.height * 40, "wide strip: keeps its proportions")
}

do {
    // A picture drawn at 3 pixels a point, as a screen capture is.
    let source = detailed(3000, 2400, seed: 13)
    let scaled = UIImage(cgImage: source, scale: 3, orientation: .up)
    let flat = messageImageData(UIImage(cgImage: source)).flatMap { Decoded($0.data) }
    let decoded = messageImageData(scaled).flatMap { Decoded($0.data) }
    check(decoded != nil && flat != nil && decoded!.width == flat!.width && decoded!.height == flat!.height, "3x picture: sized by its pixels, not its points")
}

// MARK: Transparency

do {
    let sticker = UIImage(cgImage: cutout(1024))
    let sent = messageImageData(sticker)
    let decoded = sent.flatMap { Decoded($0.data) }
    check(sent?.hasAlpha == true && decoded?.type == UTType.png.identifier, "cut-out: a PNG")
    check(decoded?.width == 1024 && decoded?.height == 1024, "cut-out: not resized")
    check(decoded?.pixel(0.02, 0.02).a == 0, "cut-out: the background stays clear")
    check(decoded?.pixel(0.5, 0.5).a == 255, "cut-out: the subject stays solid")
}

do {
    // Larger than any PNG that fits, with detail that does not compress.
    let large = UIImage(cgImage: cutout(3000, detail: true))
    let sent = messageImageData(large)
    let decoded = sent.flatMap { Decoded($0.data) }
    check(sent != nil && sent!.data.count <= limit, "large cut-out: within the limit")
    check(sent?.hasAlpha == true && decoded?.type == UTType.png.identifier, "large cut-out: still a PNG")
    check(decoded != nil && decoded!.width == decoded!.height && decoded!.width < 3000 && decoded!.width >= 64, "large cut-out: reduced in proportion")
    check(decoded?.pixel(0.02, 0.02).a == 0 && decoded?.pixel(0.5, 0.5).a == 255, "large cut-out: transparency kept")
}

do {
    // An alpha channel with every pixel solid is a photo.
    let solid = bitmap(1200, 900, alpha: .premultipliedLast) { $0.draw(detailed(1200, 900, seed: 17), in: CGRect(x: 0, y: 0, width: 1200, height: 900)) }
    check(!imageHasAlpha(UIImage(cgImage: solid)), "solid picture with an alpha channel: no transparency found")
    let sent = messageImageData(UIImage(cgImage: solid))
    check(sent?.hasAlpha == false && sent.flatMap { Decoded($0.data) }?.type == UTType.jpeg.identifier, "solid picture with an alpha channel: a JPEG")
    check(!imageHasAlpha(jpegImage(smooth(300, 200))), "picture without an alpha channel: no transparency")
    check(imageHasAlpha(UIImage(cgImage: cutout(200))), "cut-out: transparency found")
    // One clear pixel in a large picture is still transparency.
    let pinhole = bitmap(3000, 2400, alpha: .premultipliedLast) { context in
        context.setFillColor(CGColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 3000, height: 2400))
        context.clear(CGRect(x: 1500, y: 1200, width: 1, height: 1))
    }
    check(messageImageData(UIImage(cgImage: pinhole))?.hasAlpha == true, "one clear pixel: still sent with transparency")
}

// MARK: Picked files

for orientation in 1...8 {
    // What a viewer shows for this stored picture and orientation tag.
    let stored = quadrants(4032, 3024)
    let data = file(stored, orientation: orientation)
    let expected = Decoded(data)!
    let turned = orientation >= 5
    check(expected.width == (turned ? 3024 : 4032), "orientation \(orientation): fixture is \(turned ? "turned" : "level")")
    let picked = messageImage(from: data)
    check(picked != nil, "orientation \(orientation): large file decoded")
    guard let picked else { continue }
    let size = pixels(picked)
    check(Double(size.width * size.height) / 1_000_000 <= budget, "orientation \(orientation): decoded within the pixel budget")
    check(Double(size.width * size.height) / 1_000_000 > budget * 0.97, "orientation \(orientation): decoded no smaller than the budget")
    check((size.width < size.height) == turned, "orientation \(orientation): decoded upright")
    let sent = messageImageData(picked).flatMap { Decoded($0.data) }
    let corners: [(Double, Double)] = [(0.1, 0.1), (0.9, 0.1), (0.1, 0.9), (0.9, 0.9)]
    let same = sent.map { sent in corners.allSatisfy { corner in
        let want = expected.pixel(corner.0, corner.1)
        return sent.shows((want.r, want.g, want.b), corner.0, corner.1)
    } }
    check(same == true, "orientation \(orientation): large file shows as a viewer shows it")

    // A file small enough to be decoded as it is.
    let small = file(quadrants(800, 600), orientation: orientation)
    let smallExpected = Decoded(small)!
    let smallSent = messageImage(from: small).flatMap { messageImageData($0) }.flatMap { Decoded($0.data) }
    let smallSame = smallSent.map { sent in sent.width == smallExpected.width && corners.allSatisfy { corner in
        let want = smallExpected.pixel(corner.0, corner.1)
        return sent.shows((want.r, want.g, want.b), corner.0, corner.1)
    } }
    check(smallSame == true, "orientation \(orientation): small file shows as a viewer shows it")
}

do {
    let within = messageImage(from: file(smooth(1600, 1200)))
    check(within.map(pixels)?.width == 1600 && within.map(pixels)?.height == 1200, "file within the budget: not resampled")
    check(messageImage(from: Data("not an image".utf8)) == nil, "file that is not an image: refused")
    check(messageImage(from: Data()) == nil, "empty file: refused")
    let truncated = file(detailed(3000, 2000, seed: 23)).prefix(900)
    _ = messageImage(from: Data(truncated))
    check(true, "truncated file: no crash")

    // A PNG file with transparency, larger than the budget.
    let png = file(cutout(3000), type: .png)
    let picked = messageImage(from: png)
    check(picked.map(imageHasAlpha) == true, "large PNG file: transparency survives decoding")
    let sent = picked.flatMap { messageImageData($0) }
    check(sent?.hasAlpha == true && sent.flatMap { Decoded($0.data) }?.pixel(0.02, 0.02).a == 0, "large PNG file: sent with a clear background")

    // 48 megapixels.
    let huge = messageImage(from: file(smooth(8064, 6048)))
    let size = huge.map(pixels)
    check(size != nil && Double(size!.width * size!.height) / 1_000_000 <= budget && size!.width > 2300, "48 megapixel file: decoded within the pixel budget")
}

do {
    // What the composer holds for each picked picture until it is sent.
    func held(_ data: Data) -> CGImage? { messageImage(from: data)?.cgImage }
    func megabytes(_ image: CGImage?) -> Int { image.map { $0.bytesPerRow * $0.height / 1_000_000 } ?? -1 }
    let plain = held(file(detailed(4032, 3024, seed: 29)))
    check(plain?.bitsPerPixel == 32 && plain?.colorSpace?.name == CGColorSpace.sRGB, "large sRGB file: held at 8 bits a channel in sRGB")
    let wideFile = file(stored(quadrants(4032, 3024), in: displayP3))
    let wide = held(wideFile)
    check(wide?.bitsPerPixel == 32 && wide?.colorSpace?.name == CGColorSpace.displayP3, "large wide-gamut file: held at 8 bits a channel in Display P3")
    check(megabytes(wide) > 0 && megabytes(wide) <= 17, "large wide-gamut file: held in no more than 17 MB")
    let other = held(file(stored(quadrants(4032, 3024), in: CGColorSpace(name: CGColorSpace.adobeRGB1998)!)))
    check(other?.colorSpace?.name == CGColorSpace.displayP3, "large file in another colour space: held in a standard one")
    let deep = held(file(stored(smooth(4032, 3024), in: displayP3, bits: 16), type: .png))
    check(deep?.bitsPerPixel == 32, "large 16-bit file: held at 8 bits a channel")
    let gray = bitmapGray(4032, 3024)
    let grayHeld = messageImage(from: file(gray))
    check(grayHeld.map { Double(pixels($0).width * pixels($0).height) / 1_000_000 <= budget } == true, "large grayscale file: decoded within the pixel budget")
    check(grayHeld.flatMap { messageImageData($0) }.map { $0.data.count <= limit } == true, "large grayscale file: prepared within the limit")

    // The colours of a wide-gamut file are converted, not reinterpreted.
    let expected = Decoded(wideFile)!
    let sent = messageImage(from: wideFile).flatMap { messageImageData($0) }.flatMap { Decoded($0.data) }
    let corners: [(Double, Double)] = [(0.1, 0.1), (0.9, 0.1), (0.1, 0.9), (0.9, 0.9)]
    let same = sent.map { sent in corners.allSatisfy { corner in
        let want = expected.pixel(corner.0, corner.1)
        return sent.shows((want.r, want.g, want.b), corner.0, corner.1)
    } }
    check(same == true, "large wide-gamut file: shows as a viewer shows it")
}

do {
    // The loader behind every picker and paste. Only a picture that will be
    // sent in a message is decoded to the message budget.
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    func loaded(_ data: Data, forMessage: Bool?) -> UploadContent? {
        let url = folder.appendingPathComponent(UUID().uuidString)
        try! data.write(to: url)
        return forMessage.map { UploadContent.loadFromURL(url: url, forMessage: $0) } ?? UploadContent.loadFromURL(url: url)
    }
    func size(_ content: UploadContent?) -> (width: Int, height: Int)? {
        if case let .simpleImage(image) = content { return pixels(image) }
        return nil
    }
    let photo = file(smooth(4032, 3024))
    let whole = size(loaded(photo, forMessage: nil))
    check(whole?.width == 4032 && whole?.height == 3024, "picked for a wallpaper or a profile picture: keeps every pixel")
    let asked = size(loaded(photo, forMessage: false))
    check(asked?.width == 4032 && asked?.height == 3024, "picked for anything but a message: keeps every pixel")
    let message = size(loaded(photo, forMessage: true))
    check(message != nil && Double(message!.width * message!.height) / 1_000_000 <= budget && message!.width > 2300, "picked for a message: decoded within the pixel budget")
    let small = size(loaded(file(smooth(800, 600)), forMessage: true))
    check(small?.width == 800 && small?.height == 600, "small file picked for a message: not resampled")
    for forMessage in [false, true] {
        if case .animatedImage = loaded(file(smooth(320, 240), type: .gif), forMessage: forMessage) {
            check(true, "GIF picked\(forMessage ? " for a message" : ""): left to the animated path")
        } else {
            check(false, "GIF picked\(forMessage ? " for a message" : ""): left to the animated path")
        }
        check(loaded(Data("not an image".utf8), forMessage: forMessage) == nil, "file that is not an image\(forMessage ? ", for a message" : ""): refused")
    }
    check(UploadContent.loadFromURL(url: folder.appendingPathComponent("missing"), forMessage: true) == nil, "missing file: refused")
}

// MARK: Metadata

for (name, picture) in [("large", detailed(4032, 3024, seed: 29)), ("small", smooth(1200, 900))] {
    let data = file(picture, orientation: 6, location: true)
    let source = Decoded(data)!
    check(source.properties[kCGImagePropertyGPSDictionary] != nil && (source.properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFModel] != nil, "\(name) file with a location: fixture carries it")
    let sent = messageImage(from: data).flatMap { messageImageData($0) }
    let decoded = sent.flatMap { Decoded($0.data) }
    check(decoded != nil, "\(name) file with a location: prepared")
    guard let sent, let decoded else { continue }
    let tiff = decoded.properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
    let exif = decoded.properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
    check(decoded.properties[kCGImagePropertyGPSDictionary] == nil, "\(name) file with a location: no location is sent")
    check(tiff[kCGImagePropertyTIFFMake] == nil && tiff[kCGImagePropertyTIFFModel] == nil && tiff[kCGImagePropertyTIFFSoftware] == nil, "\(name) file with a location: no camera is sent")
    check(exif[kCGImagePropertyExifDateTimeOriginal] == nil && exif[kCGImagePropertyExifLensModel] == nil, "\(name) file with a location: no capture time or lens is sent")
    let text = String(decoding: sent.data, as: UTF8.self)
    check(!text.contains("Fixture") && !text.contains("2024:03:02"), "\(name) file with a location: none of its metadata text is in the file")
}

// MARK: Previews

func previewData(_ string: String?, _ prefix: String) -> Data? {
    guard let string, string.hasPrefix(prefix) else { return nil }
    return Data(base64Encoded: String(string.dropFirst(prefix.count)))
}

for (name, picture, size) in [("photo", jpegImage(detailed(4032, 3024, seed: 31)), 14000), ("screenshot", jpegImage(textLike(1179, 2556)), 14000), ("profile picture", jpegImage(detailed(1024, 1024, seed: 37)), 12500)] {
    let preview = resizeImageToStrSizeSync(picture, maxDataSize: Int64(size))
    check(preview != nil && preview!.count <= size, "\(name) preview: within \(size) characters")
    check(preview != nil && preview!.count > size * 7 / 10, "\(name) preview: uses the size it is given")
    let data = previewData(preview, "data:image/jpg;base64,")
    let decoded = data.flatMap { Decoded($0) }
    check(decoded?.type == UTType.jpeg.identifier, "\(name) preview: a JPEG with the expected prefix")
    check(data.map(coarseness) == preferred, "\(name) preview: at the preferred quality")
    let original = pixels(picture)
    check(decoded != nil && abs(Double(decoded!.width) / Double(decoded!.height) - Double(original.width) / Double(original.height)) < 0.03, "\(name) preview: keeps its proportions")
}

do {
    let preview = resizeImageToStrSizeSync(UIImage(cgImage: cutout(1024)), maxDataSize: 14000)
    let decoded = previewData(preview, "data:image/png;base64,").flatMap { Decoded($0) }
    check(preview != nil && preview!.count <= 14000 && decoded?.type == UTType.png.identifier, "cut-out preview: a PNG with the expected prefix")
    check(decoded?.pixel(0.02, 0.02).a == 0, "cut-out preview: the background stays clear")

    let small = jpegImage(smooth(96, 64))
    let unchanged = previewData(resizeImageToStrSizeSync(small, maxDataSize: 14000), "data:image/jpg;base64,").flatMap { Decoded($0) }
    check(unchanged?.width == 96 && unchanged?.height == 64, "small picture preview: not resized")
}

// MARK: Large limits

do {
    // A wallpaper is not a message image: nothing here may cap its pixels.
    let wallpaper = jpegImage(smooth(4032, 3024))
    let data = resizeImageToDataSize(wallpaper, maxDataSize: 5_000_000, hasAlpha: false)
    let decoded = data.flatMap { Decoded($0) }
    check(decoded?.width == 4032 && decoded?.height == 3024, "wallpaper file: keeps every pixel")
    check(data.map(coarseness) == preferred, "wallpaper file: at the preferred quality")
    let string = resizeImageToStrSizeSync(wallpaper, maxDataSize: 5_000_000)
    let fromString = previewData(string, "data:image/jpg;base64,").flatMap { Decoded($0) }
    check(fromString?.width == 4032 && fromString?.height == 3024, "wallpaper string: keeps every pixel")
}

print(failures == 0 ? "Image preparation: all checks passed" : "Image preparation: \(failures) failed")
exit(failures == 0 ? 0 : 1)
