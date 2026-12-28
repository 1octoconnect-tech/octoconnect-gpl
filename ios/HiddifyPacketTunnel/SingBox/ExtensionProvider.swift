import Foundation
import HiddifyCore
import NetworkExtension
import os.log

open class ExtensionProvider: NEPacketTunnelProvider {
    public static let errorFile = FilePath.workingDirectory.appendingPathComponent("network_extension_error.log")
    private let logger = Logger(subsystem: "apple.hiddify.com.HiddifyPacketTunnel", category: "PacketTunnel")

    static func trimTail(_ url: URL, over: UInt64, keep: UInt64) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value,
              size > over,
              let h = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? h.close() }
        do {
            try h.seek(toOffset: size - keep)
            let tail = h.readDataToEndOfFile()
            try tail.write(to: url, options: .atomic)
        } catch {
            return
        }
    }

    private var systemProxyAvailable = false
    private var systemProxyEnabled = false
    private var platformInterface: ExtensionPlatformInterface!
    private var config: String!

    private var reloadInFlight = false

    var isReloading: Bool { reloadInFlight }

    private(set) var lastReloadOk = true

    func beginReload() -> Bool {
        if reloadInFlight { return false }
        reloadInFlight = true
        return true
    }

    private var memTimer: DispatchSourceTimer?

    private(set) var memPeakMB: Double = 0

    private var heapSpikeTaken: [Int: Date] = [:]
    static let heapSpikeEvery: TimeInterval = 30 * 60

    private var startedOnDemand = false

    private var startedByPush = false

    override open func startTunnel(options: [String: NSObject]?) async throws {

        try? FileManager.default.removeItem(at: ExtensionProvider.errorFile)
        try? FileManager.default.removeItem(at: FilePath.workingDirectory.appendingPathComponent("TestLog"))

        do {
            writeMessage("(packet-tunnel) starting")

            let disableMemoryLimit = false && (options?["DisableMemoryLimit"] as? NSString as? String ?? "NO") == "YES"
            let grpcServiceModePort = (options?["GrpcServiceModePort"] as? NSNumber)?.intValue ?? 17079

            var config = options?["Config"] as? NSString as? String ?? ""

            if config.isEmpty {
                let last = FilePath.workingDirectory.appendingPathComponent("config.json")
                if let saved = try? String(contentsOf: last, encoding: .utf8), !saved.isEmpty {
                    config = saved
                    startedOnDemand = true

                    let pushAt = UserDefaults(suiteName: OctoActivityShared.appGroup)?
                        .double(forKey: "octo.tunnel.pushRestartAt") ?? 0
                    startedByPush = Date().timeIntervalSince1970 - pushAt < 60
                    writeMessage("(packet-tunnel) запуск \(startedByPush ? "по пушу сервера" : "системой (On-Demand)") — последняя конфигурация, \(saved.count) байт")
                }
            }

            do {
                try FileManager.default.createDirectory(at: FilePath.workingDirectory, withIntermediateDirectories: true)
            } catch {
                writeFatalError("(packet-tunnel) error: create working directory: \(error.localizedDescription)")
                return
            }

            try createRequiredDirectories()

            let sharedDir = FilePath.sharedDirectory.relativePath
            let workDir = FilePath.workingDirectory.relativePath
            let cacheDir = FilePath.cacheDirectory.relativePath
            if platformInterface == nil {
                platformInterface = ExtensionPlatformInterface(self)
            }

            var setupError: NSError?
            let opts = MobileSetupOptions()
            opts.basePath = sharedDir
            opts.workingDir = workDir
            opts.tempDir = cacheDir
            opts.listen = "127.0.0.1:\(grpcServiceModePort)"
            opts.secret = ""
            opts.debug = false
            opts.mode = 4
            opts.fixAndroidStack = false

            MobileSetup(opts,
                platformInterface,
                &setupError
            )

            if let setupError = setupError {
                throw setupError
            }

            LibboxSetMemoryLimit(!disableMemoryLimit)

            writeMessage("(packet-tunnel) setup completed successfully")

            if config.isEmpty {
                writeFatalError("(packet-tunnel) error: no config provided in start options")
                throw NSError(domain: "com.app.octovpn", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "empty tunnel config"])
            }
            try await startService1(config)
            startMemorySampler()

        } catch {
            logger.error("Tunnel setup failed: \(error.localizedDescription)")
            writeFatalError("(packet-tunnel) setup failed: \(error.localizedDescription)")
            throw error
        }
    }

    private func startService1(_ config: String) async throws {
        writeMessage("Starting service")
        var error: NSError?

        let configURL = FilePath.workingDirectory.appendingPathComponent("config.json")
        do {
            try config.write(to: configURL, atomically: true, encoding: .utf8)
            writeMessage("(packet-tunnel) wrote config (\(config.count) bytes) → \(configURL.path)")
        } catch {
            writeFatalError("(packet-tunnel) error: write config: \(error.localizedDescription)")
            throw error
        }

        setenv("GOTRACEBACK", "all", 1)
        let stderrLog = FilePath.workingDirectory.appendingPathComponent("ne_stderr.log")

        Self.trimTail(stderrLog, over: 2 * 1024 * 1024, keep: 512 * 1024)

        let boxLog = FilePath.workingDirectory.appendingPathComponent("box.log")
        Self.trimTail(boxLog, over: 2 * 1024 * 1024, keep: 512 * 1024)
        for log in [boxLog, stderrLog] {
            if !FileManager.default.fileExists(atPath: log.path) {
                FileManager.default.createFile(atPath: log.path, contents: nil)
            }
            if let h = try? FileHandle(forWritingTo: log) {
                h.seekToEndOfFile()
                h.write("=== session start \(Date()) ===\n".data(using: .utf8)!)
                try? h.close()
            }
        }
        freopen(stderrLog.path, "a+", stderr)
        setvbuf(stderr, nil, Int32(_IONBF), 0)
        writeMessage("(packet-tunnel) stderr → ne_stderr.log (GOTRACEBACK=all)")

        do {
            try MobileStart(configURL.path, "", &error)
            if let error = error {
                throw error
            }
            writeMessage("(packet-tunnel) service started successfully")
        } catch {
            writeFatalError("(packet-tunnel) error: start service: \(error.localizedDescription)")
            throw error
        }
    }

    private func createRequiredDirectories() throws {
        let directories = [
            FilePath.workingDirectory,
            FilePath.sharedDirectory,
            FilePath.cacheDirectory
        ]

        for directory in directories {
            do {
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: nil
                )
            } catch {
                logger.error("Failed to create directory at \(directory.path): \(error.localizedDescription)")
                throw error
            }
        }
    }

    func writeMessage(_ message: String) {
        logger.debug("\(message)")
        writeError(message)
    }

    func writeError(_ message: String) {
        let messageWithNewline = "[\(Date())] \(message)\n"
        do {
            if FileManager.default.fileExists(atPath: ExtensionProvider.errorFile.path) {
                if let fileHandle = try? FileHandle(forWritingTo: ExtensionProvider.errorFile) {
                    defer { fileHandle.closeFile() }
                    fileHandle.seekToEndOfFile()
                    if let data = messageWithNewline.data(using: .utf8) {
                        fileHandle.write(data)
                    }
                }
            } else {
                try messageWithNewline.write(to: ExtensionProvider.errorFile, atomically: true, encoding: .utf8)
            }
        } catch {
            logger.error("Failed to write to error file: \(error.localizedDescription)")
        }
    }

    public func writeFatalError(_ message: String) {
        logger.fault("Fatal error: \(message)")
        writeError("FATAL: \(message)")
        cancelTunnelWithError(NSError(domain: "ExtensionProvider", code: 0, userInfo: [NSLocalizedDescriptionKey: message]))
    }

    override open func stopTunnel(with reason: NEProviderStopReason) async {

        writeMessage("(packet-tunnel) stopping, reason: \(reason)")

        logMem("stopTunnel: причина \(reason.rawValue) (\(Self.stopReasonName(reason)))")
        stopService()

    }

    func residentMemoryMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return -1 }

        return Double(info.phys_footprint) / 1024.0 / 1024.0
    }

    private func logMem(_ line: String) {
        let f = FilePath.workingDirectory.appendingPathComponent("ne_mem.log")
        let msg = "[\(Date())] \(line)\n"
        if let h = try? FileHandle(forWritingTo: f) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            if let d = msg.data(using: .utf8) { h.write(d) }
        } else {
            try? msg.write(to: f, atomically: true, encoding: .utf8)
        }
        trimMemLog(f)
    }

    private func trimMemLog(_ f: URL) {
        let cap = 32 * 1024
        guard let size = (try? FileManager.default.attributesOfItem(atPath: f.path))?[.size] as? Int,
              size > cap * 2 else { return }
        guard let data = try? Data(contentsOf: f) else { return }
        let tail = data.suffix(cap)
        try? tail.write(to: f)
    }

    static let heapSpikeThresholdsMB = [38, 43]
    static let heapSpikeSteepWindow = 10
    static let heapSpikeSteepMB = 2.0
    private var heapSpikeInFlight = false

    private func captureHeapSpike(thresholdMB: Int, footprintMB: Double) {
        let base = "http://127.0.0.1:10865"
        let file = FilePath.workingDirectory.appendingPathComponent("ne_heap_spike_\(thresholdMB).txt")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 3
        cfg.connectionProxyDictionary = [:]
        let session = URLSession(configuration: cfg)
        var parts: [String] = ["=== СНИМОК ПРИ РОСТЕ ПАМЯТИ: \(Date()) footprint=\(String(format: "%.1f", footprintMB)) MB (порог \(thresholdMB)) ==="]
        let group = DispatchGroup()

        let sources: [(key: String, url: String)] = [
            ("memory", base + "/debug/memory"),
            ("goroutines", base + "/debug/pprof/goroutine?debug=1"),
            ("connections", "http://127.0.0.1:10864/connections"),
        ]
        var got: [String: String] = [:]
        let lock = NSLock()
        for src in sources {
            guard let url = URL(string: src.url) else { continue }
            group.enter()
            session.dataTask(with: url) { data, _, err in
                let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? "ошибка: \(err?.localizedDescription ?? "пусто")"
                lock.lock(); got[src.key] = text; lock.unlock()
                group.leave()
            }.resume()
        }
        group.notify(queue: DispatchQueue.global(qos: .utility)) { [weak self] in
            session.finishTasksAndInvalidate()
            self?.heapSpikeInFlight = false
            for src in sources { parts.append("--- \(src.key) ---\n\(got[src.key] ?? "")") }
            let text = parts.joined(separator: "\n")
            try? text.write(to: file, atomically: true, encoding: .utf8)
            self?.logMem("heap snapshot saved (порог \(thresholdMB) МБ, \(text.utf8.count) байт)")
        }
    }

    private var onlinePingInFlight = false
    private var lastOnlinePingProtocol: String?
    private func postOnlinePing(mb: Double, peak: Double) {
        guard !onlinePingInFlight,
              let t = UserDefaults(suiteName: FilePath.groupName)?.dictionary(forKey: "OctoNeOnlinePing"),
              let s = t["url"] as? String, let url = URL(string: s),
              let token = t["token"] as? String, let mgr = t["manager_id"] as? Int else { return }
        var body: [String: Any] = ["manager_id": mgr, "mem_platform": "ios",
                                   "mem_mb": (mb * 10).rounded() / 10, "mem_peak_mb": (peak * 10).rounded() / 10]
        if let p = t["protocol"] as? String, !p.isEmpty { body["protocol"] = p }

        let sentProtocol = body["protocol"] as? String ?? "—"
        if sentProtocol != lastOnlinePingProtocol {
            lastOnlinePingProtocol = sentProtocol
            writeMessage("(packet-tunnel) отметка «в сети»: протокол \(sentProtocol)")
        }
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.httpBody = data
        onlinePingInFlight = true
        URLSession.shared.dataTask(with: req) { [weak self] _, _, _ in
            self?.onlinePingInFlight = false
        }.resume()
    }

    private func startMemorySampler(afterReload: Bool = false) {
        memPeakMB = 0
        heapSpikeTaken = [:]
        logMem("=== session start (mem sampler @1s)\(afterReload ? " — смена протокола без снятия туннеля" : startedByPush ? " — запуск по пушу сервера" : startedOnDemand ? " — запуск системой (On-Demand)" : "") ===")
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now() + 1, repeating: 1.0)

        var lastLoggedMB = -1.0
        var sinceHeartbeat = 0
        var sinceOnlinePing = 50
        var recentMB: [Double] = []
        var deferredLogged: Set<Int> = []
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let mb = self.residentMemoryMB()
            let newPeak = mb > self.memPeakMB
            if newPeak { self.memPeakMB = mb }
            recentMB.append(mb)
            if recentMB.count > Self.heapSpikeSteepWindow { recentMB.removeFirst() }
            let steep = mb - (recentMB.min() ?? mb) >= Self.heapSpikeSteepMB
            deferredLogged = deferredLogged.filter { mb >= Double($0) }
            for th in Self.heapSpikeThresholdsMB.reversed() where mb >= Double(th)
                && Date().timeIntervalSince(self.heapSpikeTaken[th] ?? .distantPast) >= Self.heapSpikeEvery {
                if steep || self.heapSpikeInFlight {
                    if deferredLogged.insert(th).inserted {
                        self.logMem(String(format: "heap snapshot deferred (порог %d МБ, %.1f МБ, растёт)", th, mb))
                    }
                    break
                }
                deferredLogged.remove(th)
                self.heapSpikeTaken[th] = Date()
                self.heapSpikeInFlight = true
                self.captureHeapSpike(thresholdMB: th, footprintMB: mb)
                break
            }
            sinceHeartbeat += 1
            sinceOnlinePing += 1
            if sinceOnlinePing >= 60 {
                sinceOnlinePing = 0
                self.postOnlinePing(mb: mb, peak: self.memPeakMB)
            }
            let moved = abs(mb - lastLoggedMB) >= 1.0
            guard newPeak || moved || sinceHeartbeat >= 60 else { return }
            lastLoggedMB = mb
            sinceHeartbeat = 0
            self.logMem(String(format: "footprint=%.1f MB peak=%.1f MB", mb, self.memPeakMB))
        }
        memTimer?.cancel()
        memTimer = t
        t.resume()
    }

    private func stopService() {
        logger.debug("Stopping service")
        memTimer?.cancel(); memTimer = nil
        logMem(String(format: "=== stopService (clean) peak=%.1f MB ===", memPeakMB))
        MobileClose(4)
        if let platformInterface {
            platformInterface.reset()
        }
    }

    @discardableResult
    func reloadService(alreadyClaimed: Bool = false) async -> Bool {

        if !alreadyClaimed {
            if reloadInFlight {
                writeMessage("(packet-tunnel) перезапуск уже идёт — второй запрос отклонён")
                return false
            }
            reloadInFlight = true
        }
        defer { reloadInFlight = false }

        writeMessage("(packet-tunnel) перезапуск ядра с новой конфигурацией")
        lastReloadOk = false
        let pending = FilePath.workingDirectory.appendingPathComponent("pending_config.json")
        guard let config = try? String(contentsOf: pending, encoding: .utf8),
              !config.isEmpty else {
            writeMessage("(packet-tunnel) перезапуск отменён: конфигурации нет")
            return false
        }

        let previous = try? String(
            contentsOf: FilePath.workingDirectory.appendingPathComponent("config.json"),
            encoding: .utf8)

        stopService()

        defer { startMemorySampler(afterReload: true) }
        do {
            try await startService1(config)
            try? FileManager.default.removeItem(at: pending)
            writeMessage("(packet-tunnel) ядро поднято, туннель не снимался")
            lastReloadOk = true
            return true
        } catch {

            writeMessage("(packet-tunnel) перезапуск не удался: \(error.localizedDescription)")

            if let previous, !previous.isEmpty {
                do {
                    try await startService1(previous)
                    writeMessage("(packet-tunnel) вернули прежнюю конфигурацию")
                } catch {
                    writeMessage("(packet-tunnel) прежняя конфигурация тоже не поднялась: \(error.localizedDescription)")
                }
            }
            return false
        }
    }

    override open func handleAppMessage(_ messageData: Data) async -> Data? {
        logger.debug("Handling app message")
        return messageData
    }

    static func stopReasonName(_ r: NEProviderStopReason) -> String {
        switch r {
        case .none: return "none"
        case .userInitiated: return "userInitiated"
        case .providerFailed: return "providerFailed"
        case .noNetworkAvailable: return "noNetworkAvailable"
        case .unrecoverableNetworkChange: return "unrecoverableNetworkChange"
        case .providerDisabled: return "providerDisabled"
        case .authenticationCanceled: return "authenticationCanceled"
        case .configurationFailed: return "configurationFailed"
        case .idleTimeout: return "idleTimeout"
        case .configurationDisabled: return "configurationDisabled"
        case .configurationRemoved: return "configurationRemoved"
        case .superceded: return "superceded"
        case .userLogout: return "userLogout"
        case .userSwitch: return "userSwitch"
        case .connectionFailed: return "connectionFailed"
        case .sleep: return "sleep"
        case .appUpdate: return "appUpdate"
        @unknown default: return "unknown"
        }
    }

    override open func sleep() async {
        logMem("sleep: система усыпляет расширение")
        logger.debug("Entering sleep mode")

    }

    override open func wake() {
        logMem("wake: система будит расширение")
        logger.debug("Waking from sleep")
        MobileWake()

    }
}

extension ExtensionProvider {
    enum ExtensionError: Error {
        case configurationMissing
        case directoryCreationFailed
        case serviceStartFailed

        var localizedDescription: String {
            switch self {
            case .configurationMissing:
                return "Configuration not provided"
            case .directoryCreationFailed:
                return "Failed to create required directories"
            case .serviceStartFailed:
                return "Failed to start the service"
            }
        }
    }
}
