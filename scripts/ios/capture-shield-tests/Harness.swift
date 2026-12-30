import OSLog
import SwiftUI
import UIKit

let logger = Logger()

@main
struct CaptureShieldHarnessApp: App {
    var body: some Scene {
        WindowGroup { HarnessView().background(XauXatCaptureShieldAnchor()) }
    }
}

/// A bright screen, so that anything of it left in a capture is easy to find.
struct HarnessView: View {
    @State private var text = ""
    @State private var taps = 0
    @State private var sheet = false

    var body: some View {
        ZStack {
            Color.green.ignoresSafeArea()
            VStack(spacing: 24) {
                Text(verbatim: "Private message").accessibilityIdentifier("private")
                Text(verbatim: "Taps \(taps)").accessibilityIdentifier("taps")
                Button("Tap") { taps += 1 }
                TextField("Message", text: $text).accessibilityIdentifier("message")
                Button("Sheet") { sheet = true }
                controls
            }
            .padding()
        }
        .sheet(isPresented: $sheet) {
            ZStack {
                Color.green.ignoresSafeArea()
                VStack(spacing: 24) {
                    Text(verbatim: "Private sheet").accessibilityIdentifier("private.sheet")
                    Button("Close sheet") { sheet = false }
                }
            }
        }
    }

    @ViewBuilder private var controls: some View {
        Button("Screenshot") {
            NotificationCenter.default.post(name: UIApplication.userDidTakeScreenshotNotification, object: nil)
        }
        Button("Record for 4 seconds") {
            setRecording(true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { setRecording(false) }
        }
    }

    private func setRecording(_ recording: Bool) {
        XauXatCaptureShield.shared.screenIsCaptured = { recording }
        NotificationCenter.default.post(name: UIScreen.capturedDidChangeNotification, object: nil)
    }
}
