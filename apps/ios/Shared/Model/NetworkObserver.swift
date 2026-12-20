//
//  NetworkObserver.swift
//  SimpleX (iOS)
//
//  Created by Avently on 05.04.2024.
//  Copyright © 2024 SimpleX Chat. All rights reserved.
//

import Foundation
import Network
import SimpleXChat

class NetworkObserver {
    static let shared = NetworkObserver()
    private let queue = DispatchQueue(label: "pt.exsoria.xauxat.NetworkObserver")
    // All monitor state is owned by queue. Old monitor callbacks are ignored.
    private var prevInfo: UserNetworkInfo?
    private var prevPath: NWPath?
    private var monitor: NWPathMonitor?
    private var monitorGeneration = UUID()

    func startMonitor() {
        queue.async { [self] in
            guard monitor == nil else { return }
            let generation = UUID()
            monitorGeneration = generation
            prevInfo = nil
            prevPath = nil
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

    private func networkPathChanged(path: NWPath) {
        let info = UserNetworkInfo(
            networkType: networkTypeFromPath(path),
            online: path.status == .satisfied
        )
        let infoChanged = prevInfo != info
        let pathChanged = prevPath != path
        let matchingRoute = pathChanged && !infoChanged && info.online
            && (info.networkType == .wifi || info.networkType == .cellular)
            && prevPath.map { sameRouteHints($0, path) } == true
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
    private func sameRouteHints(_ old: NWPath, _ new: NWPath) -> Bool {
        func interfaces(_ path: NWPath) -> Set<Int> {
            Set(path.availableInterfaces.filter { path.usesInterfaceType($0.type) }.map(\.index))
        }
        return old.supportsIPv4 == new.supportsIPv4 && old.supportsIPv6 == new.supportsIPv6
            && old.usesInterfaceType(.other) == new.usesInterfaceType(.other)
            && interfaces(old) == interfaces(new) && Set(old.gateways) == Set(new.gateways)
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
