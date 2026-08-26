

import Foundation
import NetworkExtension

class PacketTunnelProvider: ExtensionProvider {

    private var upload: Int64 = 0
    private var download: Int64 = 0
    private var trafficLock: NSLock = NSLock()

    private var trafficReader: TrafficReader!

    private var currentOutbound: String = ""
    private var outboundPoller: Task<Void, Never>?
    private var cardPusher: Task<Void, Never>?

    private var lastUp: Int64 = 0
    private var lastDown: Int64 = 0

    override func startTunnel(options: [String : NSObject]?) async throws {
        NSLog("H?C1")
        try await super.startTunnel(options: options)
        trafficReader = TrafficReader { [unowned self] traffic in
            trafficLock.lock()
            upload += traffic.up
            download += traffic.down
            trafficLock.unlock()
        }
        startOutboundPolling()
        startCardPushing()
    }

    override func stopTunnel(with reason: NEProviderStopReason) async {
        outboundPoller?.cancel()
        outboundPoller = nil
        cardPusher?.cancel()
        cardPusher = nil

        LiveActivityFromTunnel.reportSessionEnded()
        LiveActivityFromTunnel.markStopped()

        DisconnectNotifier.notifyIfBroken(reason)
        await super.stopTunnel(with: reason)
    }

    override func handleAppMessage(_ messageData: Data) async -> Data? {
        let message = String(data: messageData, encoding: .utf8)
        switch message {
        case "stats":
            trafficLock.lock()
            let up = upload, down = download
            trafficLock.unlock()

            return "\(up),\(down),\(currentOutbound)".data(using: .utf8)!
        case "reload":

            guard beginReload() else {
                return "busy".data(using: .utf8)!
            }
            currentOutbound = ""
            Task { await reloadService(alreadyClaimed: true) }
            return "accepted".data(using: .utf8)!
        case "reloadState":

            return (isReloading ? "busy" : "idle").data(using: .utf8)!
        default:
            return nil
        }
    }

    private func startCardPushing() {
        cardPusher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard let self else { return }
                self.trafficLock.lock()
                let up = self.upload
                let down = self.download
                self.trafficLock.unlock()
                let upBps = max(0, Int((up - self.lastUp) / 20))
                let downBps = max(0, Int((down - self.lastDown) / 20))
                self.lastUp = up
                self.lastDown = down
                LiveActivityFromTunnel.push(upBps: upBps, downBps: downBps)
            }
        }
    }

    private func startOutboundPolling() {
        outboundPoller = Task(priority: .background) { [weak self] in
            while !Task.isCancelled {
                await self?.refreshCurrentOutbound()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    private func refreshCurrentOutbound() async {
        guard let url = URL(string: "http://127.0.0.1:10864/proxies") else { return }
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let proxies = root["proxies"] as? [String: Any] else { return }

        func node(_ name: String) -> [String: Any]? { proxies[name] as? [String: Any] }
        func isGroup(_ n: [String: Any]) -> Bool {
            let t = (n["type"] as? String)?.lowercased() ?? ""
            return t == "selector" || t == "urltest" || t == "fallback"
        }

        var name: String? = ["Select", "select", "GLOBAL", "Auto"].first { node($0) != nil }
        if name == nil {
            name = proxies.first { key, value in
                guard let n = value as? [String: Any] else { return false }
                return isGroup(n)
            }?.key
        }

        var resolved = ""
        var hops = 0
        while let current = name, let n = node(current), hops < 5 {
            hops += 1
            guard isGroup(n), let now = n["now"] as? String, !now.isEmpty else { break }
            resolved = now
            name = now
        }
        if !resolved.isEmpty {
            currentOutbound = resolved
        }
    }
}
