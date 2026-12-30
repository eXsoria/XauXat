import AVFoundation

// Voice messages are written by the system AAC encoder. These checks run the
// production settings and the production padding removal on such files.

setvbuf(stdout, nil, _IOLBF, 0)
var failures = 0
func check(_ condition: Bool, _ name: String) {
    print((condition ? "PASS " : "FAIL ") + name)
    if !condition { failures += 1 }
}

var backupExclusions: [URL] = []
func excludeFromSystemBackup(_ url: URL) -> Bool {
    backupExclusions.append(url)
    return true
}

let work = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

// MARK: Recordings

/// A deterministic voiced signal with syllable pauses, as 16 kHz mono floats.
func voiced(seconds: Double, seed: UInt64) -> [Float] {
    var state = seed
    func noise() -> Float {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Float(Int64(bitPattern: state >> 11) % 2001 - 1000) / 1000
    }
    let rate = 16000.0
    var phase = 0.0
    return (0..<Int(seconds * rate)).map { index in
        let time = Double(index) / rate
        let pitch = 130 + 40 * sin(2 * .pi * 0.7 * time)
        phase += 2 * .pi * pitch / rate
        let syllable = max(0, sin(2 * .pi * 3.1 * time))
        var sample = 0.0
        for harmonic in 1...24 {
            let frequency = pitch * Double(harmonic)
            let formant = exp(-pow((frequency - 700) / 500, 2)) + 0.6 * exp(-pow((frequency - 1900) / 700, 2)) + 0.05
            sample += formant * sin(phase * Double(harmonic))
        }
        return Float(0.12 * syllable * sample) + 0.004 * noise()
    }
}

func write(_ samples: [Float], to url: URL, settings: [String: Any]) throws {
    let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
    var file: AVAudioFile? = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    var position = 0
    while position < samples.count {
        let count = min(4096, samples.count - position)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
        buffer.frameLength = AVAudioFrameCount(count)
        samples.withUnsafeBufferPointer { source in
            buffer.floatChannelData![0].update(from: source.baseAddress! + position, count: count)
        }
        try file!.write(from: buffer)
        position += count
    }
    file = nil // Closing writes the index.
}

func decoded(_ url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    var samples: [Float] = []
    let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192)!
    while file.framePosition < file.length {
        try file.read(into: buffer)
        if buffer.frameLength == 0 { break }
        samples.append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }
    return samples
}

func audioOffset(_ data: Data) -> Int {
    var position = 0
    while position + 8 <= data.count {
        let size = data[position..<(position + 4)].reduce(0) { $0 << 8 | Int($1) }
        if String(decoding: data[(position + 4)..<(position + 8)], as: UTF8.self) == "mdat" { return position }
        guard size >= 8 else { return -1 }
        position += size
    }
    return -1
}

func duration(_ url: URL) -> TimeInterval { (try? AVAudioPlayer(contentsOf: url))?.duration ?? 0 }

let production = XauXatVoiceEncoding.settings(sampleRate: 16000, channels: 1)
check(production[AVEncoderBitRateKey] as? Int == 20_000, "16 kHz mono speech uses compact AAC")
var compactSizes: [Int: Int] = [:]
for seconds in [1, 5, 30, 120] {
    let url = work.appendingPathComponent("voice-\(seconds).m4a")
    try write(voiced(seconds: Double(seconds), seed: UInt64(seconds)), to: url, settings: production)
    let original = try Data(contentsOf: url)
    let before = try decoded(url)
    let length = duration(url)
    backupExclusions = []
    AudioPlayer.removeContainerPadding(at: url)
    let compact = try Data(contentsOf: url)
    let after = try decoded(url)
    compactSizes[seconds] = compact.count
    print("     \(seconds) s: \(original.count) -> \(compact.count) bytes, audio at \(audioOffset(original)) -> \(audioOffset(compact))")
    check(audioOffset(original) < 4096 || compact.count < original.count, "\(seconds) s: reserved container space is removed")
    check(audioOffset(compact) > 0 && audioOffset(compact) < 4096 + seconds * 100, "\(seconds) s: the audio follows the index")
    check(original.suffix(original.count - audioOffset(original)) == compact.suffix(compact.count - audioOffset(compact)),
          "\(seconds) s: the encoded audio is byte-identical")
    check(!before.isEmpty && before == after, "\(seconds) s: every decoded sample is identical")
    check(abs(duration(url) - length) < 0.001 && abs(length - Double(seconds)) < 0.2, "\(seconds) s: the duration is unchanged")
    check(compact.count == original.count || backupExclusions == [url], "\(seconds) s: the replaced file stays out of system backups")
    let again = try Data(contentsOf: url)
    AudioPlayer.removeContainerPadding(at: url)
    check(try Data(contentsOf: url) == again, "\(seconds) s: a compact recording is left as it is")
}
/// The copy that is checked before a replacement is written to the temporary directory.
func noCopyLeft() throws -> Bool {
    let files = FileManager.default
    return try files.contentsOfDirectory(atPath: work.path).allSatisfy { !$0.hasPrefix(".") }
        && files.contentsOfDirectory(atPath: files.temporaryDirectory.path).allSatisfy { !$0.hasSuffix("-compact.m4a") }
}
check(try noCopyLeft(), "no temporary copy is left behind")

// The size a recipient downloads, against the Build 377 configuration.
do {
    var previous = production
    previous[AVEncoderBitRateKey] = 32000
    let samples = voiced(seconds: 30, seed: 30)
    let url = work.appendingPathComponent("previous-30.m4a")
    try write(samples, to: url, settings: previous)
    let before = try Data(contentsOf: url).count
    let after = compactSizes[30]!
    previous[AVEncoderBitRateKey] = 28_000
    let baseline = work.appendingPathComponent("build379.m4a")
    try write(samples, to: baseline, settings: previous)
    AudioPlayer.removeContainerPadding(at: baseline)
    let prior = try Data(contentsOf: baseline).count
    print("     30 s: Build 379 file \(prior) bytes, now \(after) bytes")
    check(after < prior, "voice message is smaller even after removing padding in both versions")
    print("     30 s: Build 377 file \(before) bytes, now \(after) bytes")
    check(after < before - 20_000, "a 30 s voice message is at least 20 KB smaller than before")
    check(Double(after) / 30 < 4_400, "the encoder holds the configured rate")
    let band = try decoded(work.appendingPathComponent("voice-30.m4a"))
    check(abs(band.count - samples.count) < 4096, "the recording keeps its 16 kHz sample rate and length")
}

// A voice mask renders at the format of its source. No format the Build 377
// configuration could encode may be refused now.
var encodable = 0
for (rate, channels) in [(8000.0, 1), (11025, 1), (12000, 1), (16000, 1), (16000, 2), (22050, 1), (22050, 2), (24000, 1), (24000, 2), (32000, 1), (44100, 1), (44100, 2), (48000, 1), (48000, 2)] {
    func opens(_ settings: [String: Any]) -> Bool {
        let url = work.appendingPathComponent("format-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        return (try? AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)) != nil
    }
    let settings = XauXatVoiceEncoding.settings(sampleRate: rate, channels: AVAudioChannelCount(channels))
    var previous = settings
    previous[AVEncoderBitRateKey] = 32000
    guard opens(previous) else { continue }
    encodable += 1
    check(opens(settings), "\(Int(rate)) Hz with \(channels) channel(s) is still encodable")
}
check(encodable >= 4, "the format comparison covered formats the earlier configuration could encode")

// A paused and resumed recording is joined before it is finished: by a packet
// copy where the system allows it, by its M4A export otherwise. A host that
// refuses the packet copy (macOS 27 does) exports a file with no padding, so
// there these checks show that a joined recording is left intact, not that
// padding was removed from it.
do {
    let first = work.appendingPathComponent("part-1.m4a"), second = work.appendingPathComponent("part-2.m4a")
    try write(voiced(seconds: 4, seed: 7), to: first, settings: production)
    try write(voiced(seconds: 3, seed: 8), to: second, settings: production)
    AudioPlayer.removeContainerPadding(at: first) // The first part was finished when the recording paused.
    let composition = AVMutableComposition()
    let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
    var position = CMTime.zero
    for url in [first, second] {
        let asset = AVURLAsset(url: url)
        let source = asset.tracks(withMediaType: .audio)[0]
        try track.insertTimeRange(CMTimeRange(start: .zero, duration: asset.duration), of: source, at: position)
        position = CMTimeAdd(position, asset.duration)
    }
    let joined = work.appendingPathComponent("joined.m4a")
    var exported: String?
    for preset in [AVAssetExportPresetPassthrough, AVAssetExportPresetAppleM4A] where exported == nil {
        try? FileManager.default.removeItem(at: joined)
        let session = AVAssetExportSession(asset: composition, presetName: preset)!
        session.outputURL = joined
        session.outputFileType = .m4a
        session.metadata = []
        let done = DispatchSemaphore(value: 0)
        session.exportAsynchronously { done.signal() }
        done.wait()
        if session.status == .completed { exported = preset }
    }
    check(exported != nil, "a compact first part joins with the part recorded after it")
    let before = try decoded(joined), length = duration(joined), size = try Data(contentsOf: joined).count
    AudioPlayer.removeContainerPadding(at: joined)
    let compact = try Data(contentsOf: joined)
    print("     joined by \(exported ?? "nothing"): \(size) -> \(compact.count) bytes, audio at \(audioOffset(compact))")
    check(audioOffset(compact) > 0 && audioOffset(compact) < 4096, "a resumed recording has no reserved space once finished")
    check(try !before.isEmpty && before == decoded(joined), "a resumed recording decodes to identical samples")
    check(abs(duration(joined) - length) < 0.001 && abs(length - 7) < 0.3, "a resumed recording keeps its duration")
}

// MARK: Layouts

func box(_ type: String, _ body: [UInt8]) -> [UInt8] {
    let size = UInt32(body.count + 8)
    return [UInt8(size >> 24 & 255), UInt8(size >> 16 & 255), UInt8(size >> 8 & 255), UInt8(size & 255)] + Array(type.utf8) + body
}
func integer(_ value: Int, width: Int) -> [UInt8] { (0..<width).map { UInt8(value >> (8 * (width - 1 - $0)) & 255) } }
func table(_ type: String, _ offsets: [Int]) -> [UInt8] {
    box(type, [0, 0, 0, 0] + integer(offsets.count, width: 4) + offsets.flatMap { integer($0, width: type == "stco" ? 4 : 8) })
}
func index(_ tables: [[UInt8]]) -> [UInt8] {
    box("moov", box("mvhd", [UInt8](repeating: 0, count: 100)) + box("trak", box("tkhd", [UInt8](repeating: 0, count: 84))
        + box("mdia", box("minf", box("stbl", box("stsd", [0, 0, 0, 0, 0, 0, 0, 0]) + tables.flatMap { $0 })))))
}
let header = box("ftyp", Array("M4A \0\0\0\0M4A mp42isom".utf8))
let payload = (0..<600).map { UInt8($0 % 251) }

/// ftyp, moov, optional padding and the audio, with chunks at the given
/// positions inside the audio data.
func file(_ kind: String, chunks: [Int], padding: [[UInt8]], trailing: [UInt8] = []) -> (data: Data, audio: Int) {
    let placeholder = index([table(kind, chunks.map { _ in 0 })])
    let audio = header.count + placeholder.count + padding.reduce(0) { $0 + $1.count }
    let moov = index([table(kind, chunks.map { audio + 8 + $0 })])
    return (Data(header + moov + padding.flatMap { $0 } + box("mdat", payload) + trailing), audio)
}

/// The chunk offsets of a file built above.
func offsets(_ data: Data, _ kind: String, count: Int) -> [Int] {
    let bytes = [UInt8](data), needle = Array(kind.utf8), width = kind == "stco" ? 4 : 8
    guard let start = (0..<(bytes.count - 4)).first(where: { Array(bytes[$0..<($0 + 4)]) == needle }) else { return [] }
    return (0..<count).map { entry in
        bytes[(start + 12 + entry * width)..<(start + 12 + (entry + 1) * width)].reduce(0) { $0 << 8 | Int($1) }
    }
}

for kind in ["stco", "co64"] {
    let chunks = [0, 100, 250, 599]
    let padded = file(kind, chunks: chunks, padding: [box("free", [UInt8](repeating: 0, count: 5000))])
    let compact = XauXatM4APadding.removing(from: padded.data)
    check(compact?.count == padded.data.count - 5008, "\(kind): the padding box is removed")
    if let compact {
        let moved = offsets(compact, kind, count: chunks.count)
        check(audioOffset(compact) == padded.audio - 5008, "\(kind): the audio moves up by the padding")
        check(moved == chunks.map { padded.audio - 5008 + 8 + $0 }, "\(kind): every chunk offset follows the audio")
        check(zip(chunks, moved).allSatisfy { $1 < compact.count && [UInt8](compact)[$1] == payload[$0] }, "\(kind): every chunk offset addresses the same byte")
    }
}

let several = file("stco", chunks: [0, 300], padding: [box("free", [1, 2, 3]), box("skip", [UInt8](repeating: 0, count: 40)), box("wide", [])])
if let compact = XauXatM4APadding.removing(from: several.data) {
    check(compact.count == several.data.count - 11 - 48, "free and skip boxes are removed together")
    check(offsets(compact, "stco", count: 2) == [0, 300].map { several.audio - 59 + 8 + $0 }, "offsets move by the total removed")
} else {
    check(false, "free and skip boxes are removed together")
}

func untouched(_ data: Data, _ name: String) { check(XauXatM4APadding.removing(from: data) == nil, name) }
let padding = [box("free", [UInt8](repeating: 0, count: 64))]
untouched(file("stco", chunks: [0, 300], padding: []).data, "a file without padding is left as it is")
untouched(file("stco", chunks: [0, 300], padding: [], trailing: box("free", [0, 0, 0, 0])).data, "padding after the audio is left as it is")
untouched(file("stco", chunks: [0, 300], padding: padding, trailing: box("moof", [0, 0, 0, 0])).data, "a fragmented file is left as it is")
untouched(file("stco", chunks: [0, 300], padding: padding, trailing: box("meta", [0, 0, 0, 0])).data, "a file with other top-level boxes is left as it is")
untouched(file("stco", chunks: [0, 300], padding: padding, trailing: box("mdat", [1, 2, 3, 4])).data, "a file with two audio boxes is left as it is")
untouched(file("stco", chunks: [0, 600], padding: padding).data, "a chunk offset past the audio leaves the file as it is")
untouched(file("stco", chunks: [-9, 300], padding: padding).data, "a chunk offset ahead of the audio leaves the file as it is")
untouched(Data(header + padding.flatMap { $0 } + box("mdat", payload)), "a file without an index is left as it is")
untouched(Data(header + index([]) + padding.flatMap { $0 } + box("mdat", payload)), "an index without chunk offsets leaves the file as it is")
untouched(file("stco", chunks: [], padding: padding).data, "an empty chunk table leaves the file as it is")
untouched(file("co64", chunks: [], padding: padding).data, "an empty 64-bit chunk table leaves the file as it is")
untouched(Data(header + index([box("stco", [0, 0, 0, 0, 0, 0, 0, 9, 0, 0, 0, 0])]) + padding.flatMap { $0 } + box("mdat", payload)), "a chunk table longer than its box leaves the file as it is")
untouched(Data(box("moov", []) + header + padding.flatMap { $0 } + box("mdat", payload)), "a file that does not start with ftyp is left as it is")
let valid = file("stco", chunks: [0, 300], padding: padding).data
untouched(valid.dropLast(7), "a truncated file is left as it is")
untouched(valid + Data([0, 0, 0]), "trailing bytes leave the file as it is")
var wide = [UInt8](valid)
wide.replaceSubrange(header.count..<(header.count + 4), with: [0, 0, 0, 1])
untouched(Data(wide), "a 64-bit box size leaves the file as it is")
untouched(Data(), "an empty file is left as it is")
untouched(Data([0, 0, 0, 8]), "a header fragment is left as it is")

// MARK: Replacement

do {
    let url = work.appendingPathComponent("rejected.m4a")
    try valid.write(to: url)
    var offered: URL?
    check(XauXatM4APadding.strip(url) { offered = $0; return false } == 0, "a rejected copy saves nothing")
    check(try Data(contentsOf: url) == valid, "a rejected copy leaves the recording untouched")
    check(offered.map { !FileManager.default.fileExists(atPath: $0.path) } == true, "a rejected copy is deleted")
    check(XauXatM4APadding.strip(url) { (try? Data(contentsOf: $0)) == XauXatM4APadding.removing(from: valid) } == 72, "an accepted copy reports the bytes saved")
    check(try Data(contentsOf: url) == XauXatM4APadding.removing(from: valid), "an accepted copy replaces the recording")
    let unreadable = work.appendingPathComponent("not-audio.m4a")
    try valid.write(to: unreadable)
    AudioPlayer.removeContainerPadding(at: unreadable)
    check(try Data(contentsOf: unreadable) == valid, "a file that does not play is left as it is")
    AudioPlayer.removeContainerPadding(at: work.appendingPathComponent("missing.m4a"))
    check(try noCopyLeft(), "no temporary copy is left behind after replacement")
}

print(failures == 0 ? "Voice container checks passed." : "\(failures) voice container checks failed.")
exit(failures == 0 ? 0 : 1)
