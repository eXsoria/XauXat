// AppKit harness. The test script inserts the production audio layout below.
private func imageFromBase64(_ source: String?) -> NSImage? { nil }
private func durationText(_ seconds: Int) -> String {
    String(format: "%02d:%02d", seconds / 60, seconds % 60)
}
private struct ProfileImage: View {
    let imageStr: String?
    let size: CGFloat
    let color: Color
    let backgroundColor: Color
    let radiusOverride: Double
    var body: some View {
        Image(systemName: "person.crop.circle.fill").resizable().scaledToFit()
            .foregroundColor(color).frame(width: size, height: size).background(backgroundColor)
    }
}
private struct OverlayFixture: View {
    @Environment(\.sizeCategory) private var sizeCategory
    @ObservedObject var call: Call
    class Model { var activeCallViewIsCollapsed = false }
    let chatModel = Model()
    func audioDeviceButton() -> some View {
        callButton(Image(systemName: "speaker.wave.2.fill"), controlFill(false), padding: 17) {}
    }
    func toggleMicButton() -> some View {
        let muted = !call.localMediaSources.mic
        return callButton(Image(systemName: "mic.slash.fill"), controlFill(muted), padding: 19, selected: muted) {}
    }
    func realtimeVoiceMaskButton() -> some View {
        callButton(Image(systemName: "waveform"), controlFill(false), padding: 16) {}
    }
    func endCallButton() -> some View {
        callButton(Image(systemName: "phone.down.fill"), .red, padding: 18, diameter: 76) {}
    }
    var body: some View {
        EmptyView() // The render harness supplies the app layout here.
    }
}
