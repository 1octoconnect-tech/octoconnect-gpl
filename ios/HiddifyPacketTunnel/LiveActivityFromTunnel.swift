import Foundation

enum LiveActivityFromTunnel {
  static func push(upBps: Int, downBps: Int) {
    guard let store = UserDefaults(suiteName: OctoActivityShared.appGroup) else { return }
    store.set(downBps, forKey: OctoActivityShared.Key.downBps)
    store.set(upBps, forKey: OctoActivityShared.Key.upBps)

    store.set(Date().timeIntervalSince1970, forKey: OctoActivityShared.Key.lastSeen)
  }

  static func reportSessionEnded() {

    let store = UserDefaults(suiteName: OctoActivityShared.appGroup)
    func trace(_ what: String) {
      store?.set(what, forKey: "octo.widget.endReport")
      store?.set(Date().timeIntervalSince1970, forKey: "octo.widget.endReportAt")
    }

    guard let store,
          let base = store.string(forKey: "octo.api.baseUrl"), !base.isEmpty,
          let token = store.string(forKey: "octo.api.token"), !token.isEmpty,
          let url = URL(string: base + "/api/user/live-activity/end")
    else {
      trace("не отправлено: нет адреса или опознания")
      return
    }

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")

    request.timeoutInterval = 5

    let cfg = URLSessionConfiguration.ephemeral
    cfg.connectionProxyDictionary = [:]
    cfg.waitsForConnectivity = false
    cfg.timeoutIntervalForRequest = 5
    let session = URLSession(configuration: cfg)

    let semaphore = DispatchSemaphore(value: 0)
    var outcome = "ответа не дождались"
    session.dataTask(with: request) { _, response, error in
      if let error {
        outcome = "не дошло: " + error.localizedDescription
      } else if let code = (response as? HTTPURLResponse)?.statusCode {
        outcome = code == 200 ? "отправлено, сервер принял" : "сервер ответил \(code)"
      }
      semaphore.signal()
    }.resume()
    _ = semaphore.wait(timeout: .now() + 6)
    session.finishTasksAndInvalidate()
    trace(outcome)
  }

  static func markStopped() {
    guard let store = UserDefaults(suiteName: OctoActivityShared.appGroup) else { return }
    store.set("off", forKey: OctoActivityShared.Key.phase)
    store.removeObject(forKey: OctoActivityShared.Key.startedAt)
    store.set(0, forKey: OctoActivityShared.Key.downBps)
    store.set(0, forKey: OctoActivityShared.Key.upBps)

    store.set(Date().timeIntervalSince1970, forKey: OctoActivityShared.Key.lastSeen)

  }
}
