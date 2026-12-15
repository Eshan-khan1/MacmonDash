import Foundation

/// Result of the thermal fan curve.
public enum FanCommand: Equatable, Sendable {
  /// Hand control back to macOS.
  case systemAuto
  /// Manual SMC target as 0…1 of max RPM.
  case manual(level: Double)
}

/// Pure temperature → fan level math (testable without AppKit / SMC).
public enum FanCurve {
  public static let defaultRampStartF: Double = 100
  public static let defaultFullSpeedF: Double = 124
  public static let minManualLevel: Double = 0.40

  /// Map smoothed °F to a fan command.
  /// - Below `rampStartF`: system AUTO
  /// - `rampStartF`…`fullSpeedF`: linear 40%…100%
  /// - At/above `fullSpeedF`: 100%
  public static func targetLevel(
    smoothedTempF: Double,
    rampStartF: Double = defaultRampStartF,
    fullSpeedF: Double = defaultFullSpeedF
  ) -> FanCommand {
    let full = max(fullSpeedF, rampStartF + 1)
    if smoothedTempF < rampStartF {
      return .systemAuto
    }
    if smoothedTempF >= full {
      return .manual(level: 1.0)
    }
    let t = (smoothedTempF - rampStartF) / (full - rampStartF)
    let level = minManualLevel + t * (1.0 - minManualLevel)
    return .manual(level: min(max(level, minManualLevel), 1.0))
  }
}

/// Last-N temperature smoother (°F).
public struct TempSmoother: Sendable {
  private var samples: [Double] = []
  private let capacity: Int

  public init(capacity: Int = 3) {
    self.capacity = max(capacity, 1)
  }

  public mutating func push(_ tempF: Double) -> Double {
    samples.append(tempF)
    if samples.count > capacity {
      samples.removeFirst(samples.count - capacity)
    }
    return samples.reduce(0, +) / Double(samples.count)
  }

  public mutating func reset() {
    samples.removeAll(keepingCapacity: true)
  }
}
