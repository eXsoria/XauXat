import SwiftUI
import UIKit

// A sanitized home screen: the app's status row, header, navigation container and logo
// around placeholder rows. Launch arguments name the app states to show, in order, and
// the app's own rules turn each into a status, so the fixture cannot show a row the
// app never would.
enum Fixture {
    static let arguments = ProcessInfo.processInfo.arguments
    static let names = ["connecting", "idle", "failed", "offline", "relaunch", "connected"]
    static let retrying = arguments.contains("retrying")
    static let statuses = arguments.filter(names.contains).map(status)

    static func status(_ name: String) -> XauXatConnectionStatus? {
        func shown(_ engine: XauXatConnectionStatus.Engine, online: Bool = true, connected: Bool = false, relaunch: Bool = false) -> XauXatConnectionStatus? {
            XauXatConnectionStatus.current(
                connected: connected, online: online, requiresRelaunch: relaunch,
                route: XauXatConnectionStatus.route(engine: engine, refreshing: false), retrying: retrying
            )
        }
        switch name {
        case "connecting": return shown(.working)
        case "idle": return shown(.ready)
        case "failed": return shown(.failed)
        case "offline": return shown(.stopped, online: false)
        case "relaunch": return shown(.failed, relaunch: true)
        default: return shown(.ready, connected: true)
        }
    }
}

final class FixtureModel: ObservableObject {
    @Published var index = 0
    @Published var retries = 0
    @Published var scans = 0
    @Published var newChats = 0
    @Published var safeTop = -1
    @Published var headerHeight = -1

    var status: XauXatConnectionStatus? { Fixture.statuses.isEmpty ? nil : Fixture.statuses[index] }
}

private struct Rows: View {
    @ObservedObject var model: FixtureModel
    let palette: XauXatPalette
    @Binding var open: Bool

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Text(verbatim: "Chats").font(.largeTitle.bold()).padding(.horizontal, 22).padding(.vertical, 8)
                HStack(spacing: 14) {
                    Button { withAnimation(.easeInOut(duration: 0.25)) { model.index = (model.index + 1) % max(Fixture.statuses.count, 1) } } label: {
                        Text(verbatim: "Next status")
                    }
                    .accessibilityIdentifier("fixture.next")
                    Button { open = true } label: { Text(verbatim: "Open") }
                        .accessibilityIdentifier("fixture.open")
                }
                .padding(.horizontal, 22).padding(.vertical, 8)
                HStack(spacing: 10) {
                    Text(verbatim: "\(model.safeTop)").accessibilityIdentifier("fixture.safeTop")
                    Text(verbatim: "\(model.headerHeight)").accessibilityIdentifier("fixture.headerHeight")
                    Text(verbatim: "\(model.retries)").accessibilityIdentifier("fixture.retries")
                    Text(verbatim: "\(model.scans)").accessibilityIdentifier("fixture.scans")
                    Text(verbatim: "\(model.newChats)").accessibilityIdentifier("fixture.newChats")
                }
                .font(.caption).foregroundStyle(palette.muted).padding(.horizontal, 22)
                ForEach(0..<14, id: \.self) { index in
                    HStack(spacing: 12) {
                        Circle().fill(palette.raised).frame(width: 44, height: 44)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: "Contact \(index + 1)").font(.body.weight(.semibold))
                            Text(verbatim: "Sample message").font(.subheadline).foregroundStyle(palette.muted)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 22).padding(.vertical, 10)
                    .accessibilityIdentifier("fixture.row.\(index)")
                }
            }
        }
    }
}

// The same nesting as XauXatHomeView: navigation stack, tab container, header, page.
private struct Home: View {
    @ObservedObject var model: FixtureModel
    @Environment(\.colorScheme) private var scheme
    @State private var tab = XauXatTab.chats
    @State private var open = Fixture.arguments.contains("open-chat")

    var body: some View {
        let palette = XauXatPalette(scheme)
        NavStackCompat(isActive: $open, destination: {
            Text(verbatim: "Conversation")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle(Text(verbatim: "Contact 1"))
                .navigationBarTitleDisplayMode(.inline)
        }) {
            XauXatBottomNavigation(palette: palette, selection: $tab, unreadCounts: (chats: 0, groups: 0)) { tab in
                VStack(spacing: 0) {
                    XauXatHeader(
                        showsMask: tab != .settings,
                        palette: palette,
                        action: tab == .settings ? nil : { model.newChats += 1 },
                        qrAction: tab == .settings ? nil : { model.scans += 1 }
                    )
                    // The header's own height, without the background it paints above itself.
                    .background(GeometryReader { proxy in
                        Color.clear.onAppear { model.headerHeight = Int(proxy.size.height.rounded()) }
                    })
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("home.header")
                    Rows(model: model, palette: palette, open: $open)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .background(palette.background.ignoresSafeArea())
            }
            .navigationBarHidden(true)
        }
        .tint(palette.ink)
    }
}

private struct Root: View {
    @StateObject private var model = FixtureModel()

    var body: some View {
        // As ContentView.mainView composes it.
        XauXatConnectionStatusLayout(
            status: model.status,
            retrying: Fixture.retrying,
            retry: { model.retries += 1 }
        ) {
            Home(model: model)
        }
        .preferredColorScheme(Fixture.arguments.contains("light") ? .light : .dark)
        .onAppear {
            let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first }.first
            model.safeTop = Int((window?.safeAreaInsets.top ?? -1).rounded())
        }
    }
}

@main
struct ConnectionBannerHarness: App {
    var body: some Scene {
        WindowGroup { Root() }
    }
}
