//
//  NetworkObserver.swift
//  SimpleX (iOS)
//
//  Created by Avently on 05.04.2024.
//  Copyright © 2024 SimpleX Chat. All rights reserved.
//

import Foundation
import Network
import XauXatCore

class NetworkObserver {
    static let shared = NetworkObserver()
    private let queue = DispatchQueue(label: "pt.exsoria.xauxat.NetworkObserver")
    // All monitor state is owned by queue. Old monitor callbacks are ignored.
    private var prevInfo: UserNetworkInfo?
    private var prevPath: NWPath?
    private var monitor: NWPathMonitor?
    private var monitorGeneration = UUID()
    private let wifiGatewayGrace: TimeInterval
    private var gatewayGap: (id: UUID, path: NWPath, deadline: DispatchTime)?

    init(wifiGatewayGrace: TimeInterval = 8) {
        self.wifiGatewayGrace = wifiGatewayGrace
    }

    func startMonitor() {
        queue.async { [self] in
            guard monitor == nil else { return }
            let generation = UUID()
            monitorGeneration = generation
            prevInfo = nil
            prevPath = nil
            gatewayGap = nil
            let mon = NWPathMonitor()
            mon.pathUpdateHandler = { [weak self] path in
                guard let self, self.monitorGeneration == generation else { return }
                self.networkPathChanged(path: path)
            }
            monitor = mon
            mon.start(queue: queue)
        }
    }

    /// Monitoring starts before Tor/database initialization. A newly opened
    /// core still needs the cached availability, without manufacturing another
    /// path change and interrupting the route that just finished bootstrapping.
    func updateCoreNetworkInfo() {
        startMonitor()
        queue.async { [self] in
            guard let info = prevInfo, hasChatCtrl() else { return }
            do { try apiSetNetworkInfo(info) }
            catch { logger.error("XauXat could not update core network availability") }
        }
    }

    private func networkPathChanged(path: NWPath, timerFired: Bool = false) {
        let info = UserNetworkInfo(
            networkType: networkTypeFromPath(path),
            online: path.status == .satisfied
        )
        let infoChanged = prevInfo != info
        let sameLink = !infoChanged && info.online && prevPath.map { sameLinkHints($0, path) } == true
        // A path callback already queued ahead of the timer can run late.
        // Apply the original deadline to the latest snapshot in either order.
        let expired = timerFired || gatewayGap.map { DispatchTime.now() >= $0.deadline } == true
        // An online Wi-Fi snapshot can temporarily omit its gateways. Compare
        // the next snapshot with the last known route, not the empty list.
        // Never defer an offline, interface, IP family or known gateway change.
        if !expired, sameLink, info.networkType == .wifi,
           prevPath?.gateways.isEmpty == false, path.gateways.isEmpty {
            if gatewayGap != nil {
                gatewayGap?.path = path
                return // Do not move the original deadline.
            }
            let id = UUID()
            let deadline = DispatchTime.now() + wifiGatewayGrace
            gatewayGap = (id, path, deadline)
            DispatchQueue.main.async {
                XauXatConnectionRecoveryManager.shared.wifiChange(.gatewayMissing)
            }
            queue.asyncAfter(deadline: deadline) { [weak self] in
                guard let self, let gap = self.gatewayGap, gap.id == id else { return }
                self.networkPathChanged(path: gap.path, timerFired: true)
            }
            return
        }
        let hadGap = gatewayGap != nil
        let pathChanged = prevPath != path || hadGap
        gatewayGap = nil
        let matchingRoute = pathChanged && sameLink && !expired
            && (info.networkType == .wifi || info.networkType == .cellular)
            && prevPath.map { Set($0.gateways) == Set(path.gateways) } == true
        let ipv6Only = path.supportsIPv6 && !path.supportsIPv4
        prevInfo = info
        prevPath = path
        DispatchQueue.main.async {
            ChatModel.shared.networkInfo = info
            let network: XauXatConnectionRecoveryManager.Network
            switch info.networkType {
            case .wifi: network = .wifi
            case .cellular: network = .cellular
            case .ethernet: network = .ethernet
            default: network = .other
            }
            if pathChanged {
                if network == .wifi, !infoChanged, info.online, hadGap || !matchingRoute {
                    let recovery = XauXatConnectionRecoveryManager.shared
                    if expired { recovery.wifiChange(.gatewayTimeout) }
                    else if matchingRoute { recovery.wifiChange(.gatewayRestored) }
                    else { recovery.wifiChange(sameLink ? .gatewayChanged : .linkChanged) }
                }
                XauXatConnectionRecoveryManager.shared.networkChanged(
                    online: info.online, network: network, ipv6Only: ipv6Only, matchingRoute: matchingRoute
                )
            } else {
                XauXatConnectionRecoveryManager.shared.networkUnchanged()
            }
            // ChatModel is main-thread state; the core call stays on the
            // observer queue, in path order.
            guard infoChanged, hasChatCtrl(), ChatModel.shared.chatInitialized else { return }
            self.queue.async {
                do { try apiSetNetworkInfo(info) }
                catch { logger.error("XauXat could not update core network availability") }
            }
        }
    }

    // NWPath equality includes more than the route. An update with matching
    // hints still merits a subscription check (two networks can share a
    // gateway). Keep the endpoints local to this comparison.
    private func sameLinkHints(_ old: NWPath, _ new: NWPath) -> Bool {
        func interfaces(_ path: NWPath) -> Set<Int> {
            Set(path.availableInterfaces.filter { path.usesInterfaceType($0.type) }.map(\.index))
        }
        return old.supportsIPv4 == new.supportsIPv4 && old.supportsIPv6 == new.supportsIPv6
            && old.usesInterfaceType(.other) == new.usesInterfaceType(.other)
            && interfaces(old) == interfaces(new)
    }

    private func networkTypeFromPath(_ path: NWPath) -> UserNetworkType {
        if path.usesInterfaceType(.wiredEthernet) {
            .ethernet
        } else if path.usesInterfaceType(.wifi) {
            .wifi
        } else if path.usesInterfaceType(.cellular) {
            .cellular
        } else if path.usesInterfaceType(.other) {
            .other
        } else {
            .none
        }
    }
}
