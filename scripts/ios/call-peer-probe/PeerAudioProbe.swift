import AVFAudio
import Foundation
import UIKit
import WebRTC

func now() -> Double { ProcessInfo.processInfo.systemUptime }
final class Tone: NSObject, RTCAudioDevice {
  let frequency: Double
  init(_ f: Double) { frequency = f }
  let deviceInputSampleRate = 48000.0, deviceOutputSampleRate = 48000.0
  let inputIOBufferDuration = 0.01, outputIOBufferDuration = 0.01
  let inputNumberOfChannels = 1, outputNumberOfChannels = 1
  let inputLatency = 0.0, outputLatency = 0.0
  private var endpoint: RTCAudioDeviceDelegate?
  private var record: DispatchSourceTimer?, play: DispatchSourceTimer?
  private let io = DispatchQueue(label: "local.synthetic.pcm", qos: .userInteractive)
  private var firstAudio: Double?
  func first() -> Double? { io.sync { firstAudio } }
  var isInitialized: Bool { endpoint != nil }
  var isPlayoutInitialized: Bool { isInitialized }
  var isRecordingInitialized: Bool { isInitialized }
  var isPlaying: Bool { play != nil }
  var isRecording: Bool { record != nil }
  func initialize(with delegate: RTCAudioDeviceDelegate) -> Bool {
    endpoint = delegate
    return true
  }
  func terminateDevice() -> Bool {
    _ = stopRecording()
    _ = stopPlayout()
    endpoint = nil
    return true
  }
  func initializeRecording() -> Bool { isInitialized }
  func initializePlayout() -> Bool { isInitialized }
  func startRecording() -> Bool {
    guard record == nil, let deliver = endpoint?.deliverRecordedData else { return isRecording }
    var phase = 0
    let timer = DispatchSource.makeTimerSource(queue: io)
    timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(1))
    timer.setEventHandler {
      var samples = (0..<480).map {
        Int16(11000 * sin(Double(phase + $0) * 2 * .pi * self.frequency / 48000))
      }
      phase += 480
      samples.withUnsafeMutableBytes { storage in
        var list = AudioBufferList(
          mNumberBuffers: 1,
          mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: 960, mData: storage.baseAddress))
        var ts = AudioTimeStamp()
        var flags = AudioUnitRenderActionFlags()
        ts.mHostTime = mach_absolute_time()
        ts.mFlags = .hostTimeValid
        _ = deliver(&flags, &ts, 1, 480, &list, nil, nil)
      }
    }
    record = timer
    timer.resume()
    return true
  }
  func startPlayout() -> Bool {
    guard play == nil, let get = endpoint?.getPlayoutData else { return isPlaying }
    let timer = DispatchSource.makeTimerSource(queue: io)
    timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(1))
    timer.setEventHandler {
      var samples = [Int16](repeating: 0, count: 480)
      samples.withUnsafeMutableBytes { storage in
        var list = AudioBufferList(
          mNumberBuffers: 1,
          mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: 960, mData: storage.baseAddress))
        var ts = AudioTimeStamp()
        var flags = AudioUnitRenderActionFlags()
        ts.mHostTime = mach_absolute_time()
        ts.mFlags = .hostTimeValid
        _ = get(&flags, &ts, 0, 480, &list)
      }
      if self.firstAudio == nil && samples.contains(where: { abs(Int($0)) > 500 }) {
        self.firstAudio = now()
      }
    }
    play = timer
    timer.resume()
    return true
  }
  func stopRecording() -> Bool {
    record?.cancel()
    record = nil
    return true
  }
  func stopPlayout() -> Bool {
    play?.cancel()
    play = nil
    return true
  }
}
let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
final class Peer: NSObject, RTCPeerConnectionDelegate {
  let candidates = IceCandidates()
  let factory: RTCPeerConnectionFactory
  let audio: Tone
  var pc: RTCPeerConnection!
  var firstICE: Double?
  private let lock = NSLock()
  func connected() -> Double? {
    lock.lock()
    defer { lock.unlock() }
    return firstICE
  }
  init(_ frequency: Double) {
    audio = Tone(frequency)
    factory = RTCPeerConnectionFactory(encoderFactory: nil, decoderFactory: nil, audioDevice: audio)
    super.init()
    let conf = RTCConfiguration()
    conf.sdpSemantics = .unifiedPlan
    conf.continualGatheringPolicy = .gatherContinually
    conf.iceServers = []
    pc = factory.peerConnection(with: conf, constraints: constraints, delegate: self)
    #if BASELINE
      candidates.bind(pc)
    #endif
    let track = factory.audioTrack(with: factory.audioSource(with: constraints), trackId: "tone")
    _ = pc.add(track, streamIds: ["audio"])
  }
  func peerConnection(_ connection: RTCPeerConnection, didChange state: RTCIceConnectionState) {
    if state == .connected || state == .completed {
      lock.lock()
      if firstICE == nil { firstICE = now() }
      lock.unlock()
    }
  }
  func peerConnection(_ connection: RTCPeerConnection, didChange state: RTCIceGatheringState) {
    if state == .complete { candidates.signal() }
  }
  func peerConnection(_ connection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
    candidates.append(candidate)
  }
  func peerConnection(_ c: RTCPeerConnection, didChange s: RTCSignalingState) {}
  func peerConnection(_ c: RTCPeerConnection, didAdd s: RTCMediaStream) {}
  func peerConnection(_ c: RTCPeerConnection, didRemove s: RTCMediaStream) {}
  func peerConnectionShouldNegotiate(_ c: RTCPeerConnection) {}
  func peerConnection(_ c: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
  func peerConnection(_ c: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
  func sendSDP(offer: Bool, to other: Peer) async throws -> (Int, Double) {
    let sdp: RTCSessionDescription = try await withCheckedThrowingContinuation { cont in
      let done: @Sendable (RTCSessionDescription?, Error?) -> Void = { description, error in
        if let description {
          cont.resume(returning: description)
        } else {
          cont.resume(throwing: error ?? CocoaError(.coderValueNotFound))
        }
      }
      if offer {
        pc.offer(for: constraints, completionHandler: done)
      } else {
        pc.answer(for: constraints, completionHandler: done)
      }
    }
    try await pc.setLocalDescription(sdp)
    let first = await candidates.initial()
    let ready = now()
    try await other.pc.setRemoteDescription(sdp)
    for candidate in first { try await other.pc.add(candidate) }
    Task {
      await candidates.sendRemaining { batch in
        for candidate in batch { try? await other.pc.add(candidate) }
      }
    }
    return (first.count, ready)
  }
  func packets() async -> Int {
    let stats: RTCStatisticsReport = await withCheckedContinuation { continuation in
      pc.statistics { continuation.resume(returning: $0) }
    }
    return stats.statistics.values.filter { $0.type == "inbound-rtp" }.compactMap {
      ($0.values["packetsReceived"] as? NSNumber)?.intValue
    }.reduce(0, +)
  }
  func close() {
    candidates.finish()
    pc.close()
  }
}
@main
final class App: UIResponder, UIApplicationDelegate {
  var window: UIWindow?
  func application(
    _ app: UIApplication, didFinishLaunchingWithOptions opts: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    window = UIWindow(frame: UIScreen.main.bounds)
    window?.rootViewController = UIViewController()
    window?.makeKeyAndVisible()
    Task { await run() }
    return true
  }
  func run() async {
    RTCInitializeSSL()
    let a = Peer(400)
    let b = Peer(1100)
    let start = now()
    func ms(_ t: Double?) -> Int { t.map { Int(($0 - start) * 1000) } ?? -1 }
    var result: [String: Any] = [:]
    do {
      let offer = try await a.sendSDP(offer: true, to: b)
      let answer = try await b.sendSDP(offer: false, to: a)
      for _ in 0..<300 {
        if a.audio.first() != nil && b.audio.first() != nil { break }
        try await Task.sleep(nanoseconds: 100_000_000)
      }
      let ar = await a.packets()
      let br = await b.packets()
      result = [
        "offer_ms": ms(offer.1), "answer_ms": ms(answer.1),
        "initial_A": offer.0, "initial_B": answer.0,
        "ice_A_ms": ms(a.connected()), "ice_B_ms": ms(b.connected()),
        "decoded_A_ms": ms(a.audio.first()), "decoded_B_ms": ms(b.audio.first()),
        "packets_A": ar, "packets_B": br,
        "passed": ar > 0 && br > 0 && a.audio.first() != nil && b.audio.first() != nil,
      ]
    } catch {
      result = ["passed": false, "error": "peer negotiation failed"]
    }
    let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("result.json")
    try? JSONSerialization.data(withJSONObject: result, options: .sortedKeys).write(
      to: url, options: .atomic)
    a.close()
    b.close()
  }
}

@objc(TestScene) final class TestScene: UIResponder, UIWindowSceneDelegate {
  var window: UIWindow?
  func scene(
    _ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions
  ) {
    guard let scene = scene as? UIWindowScene else { return }
    window = UIWindow(windowScene: scene)
    window?.rootViewController = UIViewController()
    window?.makeKeyAndVisible()
  }
}
