import Foundation
import HiddifyCore
import NetworkExtension
import os.log

open class ExtensionProvider: NEPacketTunnelProvider {
    public static let errorFile = FilePath.workingDirectory.appendingPathComponent("network_extension_error.log")
    private let logger = Logger(subsystem: "apple.hiddify.com.HiddifyPacketTunnel", category: "PacketTunnel")

    private var systemProxyAvailable = false
    private var systemProxyEnabled = false
    private var platformInterface: ExtensionPlatformInterface!
    private var config: String!

    private var reloadInFlight = false

    var isReloading: Bool { reloadInFlight }

    func beginReload() -> Bool {
        if reloadInFlight { return false }
        reloadInFlight = true
        return true
    }

    private var memTimer: DispatchSourceTimer?
    private var memPeakMB: Double = 0

    override open func startTunnel(options: [String: NSObject]?) async throws {

        try? FileManager.default.removeItem(at: ExtensionProvider.errorFile)
        try? FileManager.default.removeItem(at: FilePath.workingDirectory.appendingPathComponent("TestLog"))

        do {
            writeMessage("(packet-tunnel) starting")

            let disableMemoryLimit = false && (options?["DisableMemoryLimit"] as? NSString as? String ?? "NO") == "YES"
            let grpcServiceModePort = (options?["GrpcServiceModePort"] as? NSNumber)?.intValue ?? 17079

            let config = options?["Config"] as? NSString as? String ?? ""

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
        stopService()

    }

    private func residentMemoryMB() -> Double {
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

    private func startMemorySampler() {
        memPeakMB = 0
        logMem("=== session start (mem sampler @1s) ===")
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now() + 1, repeating: 1.0)

        var lastLoggedMB = -1.0
        var sinceHeartbeat = 0
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let mb = self.residentMemoryMB()
            let newPeak = mb > self.memPeakMB
            if newPeak { self.memPeakMB = mb }
            sinceHeartbeat += 1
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
        let pending = FilePath.workingDirectory.appendingPathComponent("pending_config.json")
        guard let config = try? String(contentsOf: pending, encoding: .utf8),
              !config.isEmpty else {
            writeMessage("(packet-tunnel) перезапуск отменён: конфигурации нет")
            return false
        }

        stopService()
        do {
            try await startService1(config)
            try? FileManager.default.removeItem(at: pending)
            writeMessage("(packet-tunnel) ядро поднято, туннель не снимался")
            return true
        } catch {

            writeMessage("(packet-tunnel) перезапуск не удался: \(error.localizedDescription)")
            return false
        }
    }

    override open func handleAppMessage(_ messageData: Data) async -> Data? {
        logger.debug("Handling app message")
        return messageData
    }

    override open func sleep() async {
        logger.debug("Entering sleep mode")

    }

    override open func wake() {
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
