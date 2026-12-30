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

    private weak var scene: UIWindowScene?
    private weak var protectedWindow: UIWindow?
    private var secureField: UITextField?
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
        guard protectedWindow !== window, let scene = window.windowScene else { return }
        start()
        self.scene = scene
        protectedWindow = window
        warningBehind = warningWindow(scene, level: .normal - 1)
        warningBehind?.isHidden = false
        excludeFromCaptures(window)
        update()
    }

    private func sceneAppears(_ scene: UIWindowScene) {
        if self.scene == nil { self.scene = scene }
        update()
    }

    private func excludeFromCaptures(_ window: UIWindow) {
        let field = UITextField(frame: window.bounds)
        field.isSecureTextEntry = true
        field.isUserInteractionEnabled = false
        field.layoutIfNeeded()
        guard let container = window.layer.superlayer, let secureLayer = field.subviews.first?.layer else {
            logger.error("XauXatCaptureShield: the app window cannot be excluded from captures")
            return
        }
        container.addSublayer(field.layer)
        secureLayer.addSublayer(window.layer)
        secureField = field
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
        guard screenIsCaptured() || screenshotWarning != nil else {
            warningInFront?.isHidden = true
            warningInFront = nil
            return
        }
        guard warningInFront == nil, let scene = scene else { return }
        protectedWindow?.endEditing(true)
        let warning = warningWindow(scene, level: .alert + 1)
        warning.accessibilityViewIsModal = true
        warning.isHidden = false
        warningInFront = warning
        UIAccessibility.post(notification: .screenChanged, argument: warning)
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
            // The window's layers must not move while UIKit is attaching this view.
            DispatchQueue.main.async { [weak self] in
                if let window = self?.window { XauXatCaptureShield.shared.protect(window) }
            }
        }
    }

    func makeUIView(context: Context) -> Anchor {
        let view = Anchor()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Anchor, context: Context) {}
}
