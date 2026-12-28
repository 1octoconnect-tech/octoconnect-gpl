import Foundation

#if canImport(AppIntents)
  import AppIntents
#endif
#if canImport(NetworkExtension)
  import NetworkExtension
#endif
#if canImport(UserNotifications)
  import UserNotifications
#endif

@available(iOS 17.0, *)
public struct OctoDisconnectIntent: LiveActivityIntent {
  public static var title: LocalizedStringResource = "Disconnect"
  public static var description = IntentDescription("Ask to confirm disconnecting the OCTO tunnel")
  public static var openAppWhenRun: Bool = false

  static let confirmWindow: TimeInterval = 5

  static let acceptWindow: TimeInterval = 8

  public init() {}

  public func perform() async throws -> some IntentResult {
    let armedAt = Date().timeIntervalSince1970
    UserDefaults(suiteName: OctoActivityShared.appGroup)?
      .set(armedAt, forKey: OctoActivityShared.Key.disconnectArmedAt)
    await OctoCardConfirm.show(untilMs: (armedAt + Self.confirmWindow) * 1000)

    try? await Task.sleep(nanoseconds: UInt64(Self.confirmWindow * 1_000_000_000))
    let still = UserDefaults(suiteName: OctoActivityShared.appGroup)?
      .double(forKey: OctoActivityShared.Key.disconnectArmedAt) ?? 0

    if still == armedAt {
      await OctoCardConfirm.show(untilMs: 0)
    }
    return .result()
  }
}

@available(iOS 17.0, *)
public struct OctoConfirmDisconnectIntent: LiveActivityIntent {
  public static var title: LocalizedStringResource = "Confirm disconnect"
  public static var description = IntentDescription("Disconnect the OCTO tunnel")

  public static var openAppWhenRun: Bool = false

  public init() {}

  public func perform() async throws -> some IntentResult {
    let store = UserDefaults(suiteName: OctoActivityShared.appGroup)
    let armedAt = store?.double(forKey: OctoActivityShared.Key.disconnectArmedAt) ?? 0
    let age = Date().timeIntervalSince1970 - armedAt

    guard armedAt > 0, age >= 0, age <= OctoDisconnectIntent.acceptWindow else {
      _ = try await OctoDisconnectIntent().perform()
      return .result()
    }
    store?.removeObject(forKey: OctoActivityShared.Key.disconnectArmedAt)

    OctoActivityRequest.post(.disconnect)

    await Self.stopTunnel()

    OctoCardOffNotice.post()
    return .result()
  }

  private static func stopTunnel() async {
    #if canImport(NetworkExtension)
      do {
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        for manager in managers {
          let status = manager.connection.status
          if status == .connected || status == .connecting || status == .reasserting {
            if manager.isOnDemandEnabled {
              manager.isOnDemandEnabled = false
              try? await manager.saveToPreferences()
            }
            manager.connection.stopVPNTunnel()
          }
        }
      } catch {

      }
    #endif
  }
}

@available(iOS 17.0, *)
public struct OctoCancelDisconnectIntent: LiveActivityIntent {
  public static var title: LocalizedStringResource = "Cancel"
  public static var description = IntentDescription("Keep the OCTO tunnel connected")
  public static var openAppWhenRun: Bool = false

  public init() {}

  public func perform() async throws -> some IntentResult {
    UserDefaults(suiteName: OctoActivityShared.appGroup)?
      .removeObject(forKey: OctoActivityShared.Key.disconnectArmedAt)
    await OctoCardConfirm.show(untilMs: 0)
    return .result()
  }
}

@available(iOS 17.0, *)
public enum OctoCardConfirm {

  public static var handler: ((Double) async -> Void)?

  static func show(untilMs: Double) async {
    await handler?(untilMs)
  }
}

enum OctoCardOffNotice {
  static func post() {
    #if canImport(UserNotifications)
      let store = UserDefaults(suiteName: OctoActivityShared.appGroup)
      let content = UNMutableNotificationContent()
      content.title = store?.string(forKey: "octo.notif.cardOffTitle") ?? "OCTO VPN отключён"
      content.body = store?.string(forKey: "octo.notif.cardOffBody")
        ?? "Отключено кнопкой на экране блокировки. Автоподключение выключено — откройте приложение, чтобы подключиться снова."
      UNUserNotificationCenter.current().add(UNNotificationRequest(
        identifier: "octo.tunnel.disconnected", content: content, trigger: nil))
    #endif
  }
}

@available(iOS 17.0, *)
public struct OctoPingIntent: LiveActivityIntent {
  public static var title: LocalizedStringResource = "Ping"
  public static var description = IntentDescription("Measure latency to the server")
  public static var openAppWhenRun: Bool = false

  public init() {}

  public func perform() async throws -> some IntentResult {
    OctoActivityRequest.post(.ping)
    return .result()
  }
}

public enum OctoActivityRequest: String {
  case disconnect
  case ping

  public static let darwinName = "com.app.octovpn.activity.request"

  public static func post(_ request: OctoActivityRequest) {
    if let store = UserDefaults(suiteName: OctoActivityShared.appGroup) {
      store.set(request.rawValue, forKey: OctoActivityShared.Key.request)
      store.set(Date().timeIntervalSince1970, forKey: OctoActivityShared.Key.requestAt)
    }
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(),
      CFNotificationName(darwinName as CFString),
      nil, nil, true
    )
  }

  public static func take(maxAge: TimeInterval = 60) -> OctoActivityRequest? {
    guard let store = UserDefaults(suiteName: OctoActivityShared.appGroup),
          let raw = store.string(forKey: OctoActivityShared.Key.request),
          let value = OctoActivityRequest(rawValue: raw)
    else { return nil }

    let at = store.double(forKey: OctoActivityShared.Key.requestAt)
    store.removeObject(forKey: OctoActivityShared.Key.request)
    store.removeObject(forKey: OctoActivityShared.Key.requestAt)

    guard at > 0, Date().timeIntervalSince1970 - at <= maxAge else { return nil }
    return value
  }
}
