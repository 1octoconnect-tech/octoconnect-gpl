import Foundation

#if canImport(ActivityKit)
  import ActivityKit
#endif

@available(iOS 16.1, *)
public struct OctoActivityAttributes: ActivityAttributes {
  public struct ContentState: Codable, Hashable {

    public enum Phase: String, Codable, Hashable {
      case connecting
      case connected
      case degraded
    }

    public var phase: Phase

    public var location: String
    public var proto: String

    public var downBps: Int
    public var upBps: Int

    public var downTotal: Int
    public var upTotal: Int

    public var pingMs: Int

    public var startedAtMs: Double

    public var confirmUntilMs: Double

    public init(
      phase: Phase,
      location: String = "",
      proto: String = "",
      downBps: Int = 0,
      upBps: Int = 0,
      downTotal: Int = 0,
      upTotal: Int = 0,
      pingMs: Int = 0,
      startedAtMs: Double = 0,
      confirmUntilMs: Double = 0
    ) {
      self.phase = phase
      self.location = location
      self.proto = proto
      self.downBps = downBps
      self.upBps = upBps
      self.downTotal = downTotal
      self.upTotal = upTotal
      self.pingMs = pingMs
      self.startedAtMs = startedAtMs
      self.confirmUntilMs = confirmUntilMs
    }

    private enum CodingKeys: String, CodingKey {
      case phase, location, proto, downBps, upBps, downTotal, upTotal, pingMs,
           startedAtMs, confirmUntilMs
    }

    public init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      phase = try c.decode(Phase.self, forKey: .phase)
      location = try c.decode(String.self, forKey: .location)
      proto = try c.decode(String.self, forKey: .proto)
      downBps = try c.decode(Int.self, forKey: .downBps)
      upBps = try c.decode(Int.self, forKey: .upBps)
      downTotal = try c.decode(Int.self, forKey: .downTotal)
      upTotal = try c.decode(Int.self, forKey: .upTotal)
      pingMs = try c.decode(Int.self, forKey: .pingMs)
      startedAtMs = try c.decode(Double.self, forKey: .startedAtMs)
      confirmUntilMs = try c.decodeIfPresent(Double.self, forKey: .confirmUntilMs) ?? 0
    }
  }

  public var startedAt: Date

  public init(startedAt: Date) {
    self.startedAt = startedAt
  }
}

public enum OctoActivityShared {

  public static let appGroup = "group.com.app.octovpn"

  public enum Key {
    public static let location = "octo.widget.location"
    public static let proto = "octo.widget.proto"
    public static let phase = "octo.widget.phase"
    public static let startedAt = "octo.widget.startedAt"
    public static let downBps = "octo.widget.downBps"
    public static let upBps = "octo.widget.upBps"

    public static let request = "octo.widget.request"
    public static let requestAt = "octo.widget.requestAt"

    public static let lastSeen = "octo.widget.lastSeen"

    public static let disconnectArmedAt = "octo.widget.disconnectArmedAt"
  }

  public static func speedText(_ bytesPerSecond: Int) -> String {
    let bits = Double(bytesPerSecond) * 8
    if bits < 1_000 { return "0" }
    if bits < 1_000_000 {
      return String(format: "%.0f Кбит/с", bits / 1_000)
    }
    if bits < 1_000_000_000 {
      let v = bits / 1_000_000
      return String(format: v < 10 ? "%.1f Мбит/с" : "%.0f Мбит/с", v)
    }
    return String(format: "%.1f Гбит/с", bits / 1_000_000_000)
  }
}
