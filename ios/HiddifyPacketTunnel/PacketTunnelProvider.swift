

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
    private var keepAlive: Task<Void, Never>?

    private var lastUp: Int64 = 0
    private var lastDown: Int64 = 0

    override func startTunnel(options: [String : NSObject]?) async throws {
        NSLog("H?C1")
        try await super.startTunnel(options: options)

        UserDefaults(suiteName: OctoActivityShared.appGroup)?
            .set("running", forKey: "octo.tunnel.lastStop")
        trafficReader = TrafficReader { [unowned self] traffic in
            trafficLock.lock()
            upload += traffic.up
            download += traffic.down
            trafficLock.unlock()
        }
        startOutboundPolling()
        startCardPushing()
        startKeepAlive()
    }

    private let keepAliveInterval: UInt64 = 15 * 60 * 1_000_000_000
    private func startKeepAlive() {
        keepAlive = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: self?.keepAliveInterval ?? 900_000_000_000)
                if Task.isCancelled { break }
                await self?.pokeChannel()
            }
        }
    }

    private func pokeChannel() async {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 10
        cfg.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: true,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: 2334,
        ]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        guard let url = URL(string: "http://cp.cloudflare.com/generate_204") else { return }
        _ = try? await session.data(from: url)
    }

    override func stopTunnel(with reason: NEProviderStopReason) async {

        UserDefaults(suiteName: OctoActivityShared.appGroup)?
            .set(reason == .userInitiated ? "user" : "involuntary",
                 forKey: "octo.tunnel.lastStop")
        outboundPoller?.cancel()
        outboundPoller = nil
        cardPusher?.cancel()
        cardPusher = nil
        keepAlive?.cancel()
        keepAlive = nil

        let store = UserDefaults(suiteName: OctoActivityShared.appGroup)
        let appStopAt = store?.double(forKey: "octo.tunnel.appStopAt") ?? 0
        store?.removeObject(forKey: "octo.tunnel.appStopAt")
        let byApp = appStopAt > 0 && Date().timeIntervalSince1970 - appStopAt < 30
        if !byApp {
            LiveActivityFromTunnel.reportSessionEnded()
        }
        LiveActivityFromTunnel.markStopped()

        DisconnectNotifier.notifyIfBroken(reason)
        await super.stopTunnel(with: reason)
    }

    private func uploadLogForApp(_ message: String) async -> Data {
        func reply(_ s: String) -> Data { s.data(using: .utf8) ?? Data() }
        let parts = message.components(separatedBy: "\n")
        let deviceId = parts.count > 1 ? parts[1] : "unknown"
        let ts = parts.count > 2 ? parts[2] : ""
        let file = FilePath.workingDirectory.appendingPathComponent("outgoing_log.txt")
        guard let store = UserDefaults(suiteName: OctoActivityShared.appGroup),
              let base = store.string(forKey: "octo.api.baseUrl"), !base.isEmpty,
              let url = URL(string: base + "/api/logs/upload") else {
            return reply("нет адреса сервера")
        }
        guard let body = try? Data(contentsOf: file) else {
            return reply("нет файла лога")
        }
        let boundary = "octo-\(UUID().uuidString)"
        var data = Data()
        func text(_ s: String) { data.append(s.data(using: .utf8) ?? Data()) }
        for (name, value) in [("device_id", deviceId), ("ts", ts)] {
            text("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
        }
        text("--\(boundary)\r\nContent-Disposition: form-data; name=\"log\"; filename=\"singbox.log\"\r\n")
        text("Content-Type: application/octet-stream\r\n\r\n")
        data.append(body)
        text("\r\n--\(boundary)--\r\n")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        do {
            let (_, response) = try await URLSession.shared.upload(for: request, from: data)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            try? FileManager.default.removeItem(at: file)
            return reply(code == 200 ? "ok" : "сервер ответил \(code)")
        } catch {
            return reply("не дошло: \(error.localizedDescription)")
        }
    }

    override func handleAppMessage(_ messageData: Data) async -> Data? {
        let message = String(data: messageData, encoding: .utf8)
        if let m = message, m.hasPrefix("uploadLog\n") {
            return await uploadLogForApp(m)
        }
        switch message {
        case "stats":
            trafficLock.lock()
            let up = upload, down = download
            trafficLock.unlock()

            let mem = String(format: "%.1f,%.1f", residentMemoryMB(), memPeakMB)
            return "\(up),\(down),\(currentOutbound)\nmem=\(mem)".data(using: .utf8)!
        case "reload":

            guard beginReload() else {
                return "busy".data(using: .utf8)!
            }
            currentOutbound = ""
            Task { await reloadService(alreadyClaimed: true) }
            return "accepted".data(using: .utf8)!
        case "reloadState":

            if isReloading { return "busy".data(using: .utf8)! }
            return (lastReloadOk ? "idle" : "idle:fail").data(using: .utf8)!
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
