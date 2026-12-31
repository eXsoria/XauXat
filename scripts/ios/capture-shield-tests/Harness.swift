import OSLog
import SwiftUI
import UIKit

let logger = Logger()

final class HarnessDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let shield = XauXatCaptureShield.shared
        if ProcessInfo.processInfo.arguments.contains("-MissingSecureLayerUntilBackground") {
            let normalLayer = shield.secureLayerForField
            shield.secureLayerForField = { _ in nil }
            NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { shield.secureLayerForField = normalLayer }
            }
        }
        shield.start()
        return true
    }
}

@main
struct CaptureShieldHarnessApp: App {
    @UIApplicationDelegateAdaptor(HarnessDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup { HarnessView().background(XauXatCaptureShieldAnchor()) }
    }
}

/// Magenta is in no wallpaper, so anything of the app left in a capture is easy to find.
struct HarnessView: View {
    @State private var text = ""
    @State private var taps = 0
    @State private var sheet = false

    var body: some View {
        ZStack {
            Color(red: 1, green: 0, blue: 1).ignoresSafeArea()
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
                Color(red: 1, green: 0, blue: 1).ignoresSafeArea()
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
        Button("Record once in the background") {
            // As from Control Center, and without the change being announced.
            NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
                Task { @MainActor in XauXatCaptureShield.shared.screenIsCaptured = { true } }
            }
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
