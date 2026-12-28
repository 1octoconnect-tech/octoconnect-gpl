

import Foundation

struct TrafficReaderUpdate: Codable {
    let up: Int64
    let down: Int64
}

class TrafficReader {
    private var task: URLSessionWebSocketTask?
    private let callback: (TrafficReaderUpdate) -> ()

    init(onUpdate: @escaping (TrafficReaderUpdate) -> ()) {
        NSLog("H?D2")
        self.callback = onUpdate
        Task(priority: .background) { [weak self] () in
            await self?.setup(initialDelay: 5_000_000_000)
        }
    }

    private func setup(initialDelay: UInt64) async {
        NSLog("H?D1")
        try? await Task.sleep(nanoseconds: initialDelay)

        while true {
            do {
                let (_, response) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:10864")!)
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                if code >= 200 && code < 300 {
                    break
                }
            } catch {

            }

            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        let task = URLSession.shared.webSocketTask(with: URL(string: "ws://127.0.0.1:10864/traffic")!)
        self.task?.cancel(with: .goingAway, reason: nil)
        self.task = task
        read()
        task.resume()
    }

    private func read() {

        task?.receive { [weak self] result in
            switch result {
            case .failure(_):

                Task(priority: .background) { [weak self] in
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    await self?.setup(initialDelay: 0)
                }
            case .success(let message):
                switch message {
                case .string(let message):
                    guard let data = message.data(using: .utf8) else {
                        break
                    }
                    guard let response = try? JSONDecoder().decode(TrafficReaderUpdate.self, from: data) else {
                        break
                    }
                    self?.callback(response)
                default:
                    break
                }
                self?.read()
            }
        }
    }
}
