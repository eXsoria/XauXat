import SwiftUI
import UIKit

/// What a screenshot or a screen recording of XauXat shows instead of the app.
struct XauXatCaptureWarningView: View {
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    private let ivory = Color(red: 222 / 255, green: 206 / 255, blue: 175 / 255)

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 28) {
                Image("xauxat-capture-blocked")
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 160, maxHeight: 147)
                    .foregroundColor(ivory)
                    .accessibilityHidden(true)
                Text("What happens on XauXat, stays on XauXat.")
                    .font(.title3.weight(.semibold))
                    .foregroundColor(ivory)
                    .multilineTextAlignment(.center)
                    // Every translation breaks before "stays on XauXat".
                    .lineLimit(2)
                    .minimumScaleFactor(0.5)
                    .accessibilityIdentifier("capture.warning")
                Image("xauxat-mask-angry")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 84)
                    .padding(.top, 24)
                    .accessibilityHidden(true)
            }
            .padding(24)
            .padding(.top, verticalSizeClass == .compact ? 0 : 40)
        }
        // A folding iPhone keeps its status bar at one side: stay in the middle of the screen.
        .ignoresSafeArea(.container, edges: .horizontal)
        // Beside a keyboard in landscape there is no room left for the warning.
        .ignoresSafeArea(.keyboard, edges: verticalSizeClass == .compact ? .all : [])
    }
}

/// Keeps the app out of screenshots and recordings.
///
/// iOS has no call that forbids a capture and reports a screenshot only after it
/// was taken. It does leave the layer of a secure text field out of every
/// capture, so the app's window is drawn inside such a layer. A second window
/// behind it holds the warning: people see the app, captures see the warning.
/// The warning also comes to the front while the screen is being recorded or
/// mirrored, and for a moment after a screenshot. When a recording is already
/// running as the app opens, the warning is there before the app's own window.
@MainActor
final class XauXatCaptureShield {
    static let shared = XauXatCaptureShield()
    static let screenshotWarningDuration: UInt64 = 3_000_000_000

    /// Replaced only by tests: a simulator never reports a recording.
    var screenIsCaptured: () -> Bool = {
        #if targetEnvironment(simulator)
        if UserDefaults.standard.bool(forKey: "XauXatSimulatedScreenRecording") { return true }
        #endif
        return UIScreen.main.isCaptured
    }

    // The test harness can simulate UIKit not having created the secure layer yet.
    var secureLayerForField: @MainActor @Sendable (UITextField) -> CALayer? = { $0.subviews.first?.layer }

    private weak var scene: UIWindowScene?
    private weak var appWindow: UIWindow?
    private var secureField: UITextField?
    private var installation: Task<Void, Never>?
    private var warningBehind: UIWindow?
    private var warningInFront: UIWindow?
    private var screenshotWarning: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    /// Call when the app launches, before it has a window.
    func start() {
        guard observers.isEmpty else { return }
        observeCaptures()
    }

    func protect(_ window: UIWindow) {
        start()
        guard let scene = window.windowScene else {
            // A window can be attached to the anchor before it has a scene.
            appWindow = window
            return
        }
        if appWindow !== window || self.scene !== scene {
            installation?.cancel()
            installation = nil
            if self.scene !== scene {
                warningInFront?.isHidden = true
                warningInFront = nil
            }
            self.scene = scene
            appWindow = window
            secureField = nil
        }
        if warningBehind?.windowScene !== scene {
            warningBehind = warningWindow(scene, level: .normal - 1)
            warningBehind?.isHidden = false
        }
        update()
    }

    private func sceneAppears(_ scene: UIWindowScene) {
        if let window = appWindow, window.windowScene === scene {
            protect(window)
            return
        }
        if self.scene == nil { self.scene = scene }
        update()
    }

    private var isProtected: Bool {
        guard let window = appWindow, let field = secureField, field.isSecureTextEntry,
              let layer = field.subviews.first?.layer else { return false }
        return window.layer.superlayer === layer
    }

    private func installIfNeeded() {
        guard let window = appWindow, !isProtected, installation == nil else { return }
        // Defer layer changes until UIKit has finished attaching the anchor. Keep
        // the front window up even if every attempt fails. Activation retries.
        installation = Task { [weak window] in
            for delay: UInt64 in [0, 100_000_000, 500_000_000] {
                if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
                guard !Task.isCancelled else { return }
                guard let window, window === appWindow, window.windowScene === scene else { break }
                if excludeFromCaptures(window) {
                    installation = nil
                    update()
                    return
                }
            }
            installation = nil
            logger.error("XauXatCaptureShield: keeping content covered until protection is available")
        }
    }

    private func excludeFromCaptures(_ window: UIWindow) -> Bool {
        let field = UITextField(frame: window.bounds)
        field.isSecureTextEntry = true
        field.isUserInteractionEnabled = false
        field.layoutIfNeeded()
        guard let container = window.layer.superlayer, let secureLayer = secureLayerForField(field) else { return false }
        container.addSublayer(field.layer)
        secureLayer.addSublayer(window.layer)
        secureField = field
        return isProtected
    }

    private func observeCaptures() {
        let center = NotificationCenter.default
        // Without waiting for the next turn of the main queue: the app would be drawn first.
        let sceneAppears: @Sendable (Notification) -> Void = { notification in
            MainActor.assumeIsolated {
                if let scene = notification.object as? UIWindowScene { XauXatCaptureShield.shared.sceneAppears(scene) }
            }
        }
        observers = [
            center.addObserver(forName: UIScene.willConnectNotification, object: nil, queue: nil, using: sceneAppears),
            center.addObserver(forName: UIScene.willEnterForegroundNotification, object: nil, queue: nil, using: sceneAppears),
            center.addObserver(forName: UIScene.didActivateNotification, object: nil, queue: nil, using: sceneAppears),
            center.addObserver(forName: UIScreen.capturedDidChangeNotification, object: nil, queue: .main) { _ in
                Task { @MainActor in XauXatCaptureShield.shared.update() }
            },
            center.addObserver(forName: UIApplication.userDidTakeScreenshotNotification, object: nil, queue: .main) { _ in
                Task { @MainActor in XauXatCaptureShield.shared.screenshotTaken() }
            }
        ]
    }

    private func screenshotTaken() {
        screenshotWarning?.cancel()
        screenshotWarning = Task {
            try? await Task.sleep(nanoseconds: Self.screenshotWarningDuration)
            guard !Task.isCancelled else { return }
            screenshotWarning = nil
            update()
        }
        update()
    }

    private func update() {
        installIfNeeded()
        let captured = screenIsCaptured() || screenshotWarning != nil
        guard captured || (appWindow != nil && !isProtected) else {
            warningInFront?.isHidden = true
            warningInFront = nil
            return
        }
        guard warningInFront == nil, let scene = scene else { return }
        appWindow?.endEditing(true)
        let warning = warningWindow(scene, level: .alert + 1)
        warning.accessibilityViewIsModal = true
        warning.isHidden = false
        warningInFront = warning
        if captured { UIAccessibility.post(notification: .screenChanged, argument: warning) }
    }

    private func warningWindow(_ scene: UIWindowScene, level: UIWindow.Level) -> UIWindow {
        let window = UIWindow(windowScene: scene)
        let controller = UIHostingController(rootView: XauXatCaptureWarningView())
        controller.view.backgroundColor = .black
        window.rootViewController = controller
        window.windowLevel = level
        return window
    }
}

/// Protects the window this view is placed in.
struct XauXatCaptureShieldAnchor: UIViewRepresentable {
    final class Anchor: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            // Cover the very first frame. Only the layer transfer is deferred.
            if let window { XauXatCaptureShield.shared.protect(window) }
        }
    }

    func makeUIView(context: Context) -> Anchor {
        let view = Anchor()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Anchor, context: Context) {}
}
