

import Foundation
import NetworkExtension
import UserNotifications

enum DisconnectNotifier {

    private static let outageDelay: TimeInterval = 20

    private static let lock = NSLock()
    private static var pending: DispatchWorkItem?
    private static let notifId = "octo.tunnel.disconnected"

    static func networkLost() {
        lock.lock(); defer { lock.unlock() }
        if pending != nil { return }
        let work = DispatchWorkItem { deliver() }
        pending = work
        DispatchQueue.global().asyncAfter(deadline: .now() + outageDelay, execute: work)
    }

    static func networkRestored() {
        lock.lock(); defer { lock.unlock() }
        pending?.cancel()
        pending = nil
        UNUserNotificationCenter.current()
            .removeDeliveredNotifications(withIdentifiers: [notifId])
    }

    static func notifyIfBroken(_ reason: NEProviderStopReason) {
        switch reason {
        case .providerFailed, .connectionFailed, .unrecoverableNetworkChange:
            deliver()
        default:
            break
        }
    }

    private static func deliver() {
        lock.lock(); pending = nil; lock.unlock()

        let store = UserDefaults(suiteName: OctoActivityShared.appGroup)
        let title = store?.string(forKey: "octo.notif.disconnectTitle") ?? "OCTO VPN"
        let body = store?.string(forKey: "octo.notif.disconnectBody")
            ?? "Соединение разорвано. Откройте приложение, чтобы переподключиться."

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: notifId, content: content, trigger: nil )

        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }
}
