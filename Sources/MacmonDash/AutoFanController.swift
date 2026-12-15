import Foundation
import MacmonDashCore

/// Always-on thermal fan brain: smoothed curve, high-load early ramp, hard limit.
final class AutoFanController {
  private var smoother = TempSmoother(capacity: 3)
  private var highLoadTicks = 0
  private var lowLoadTicks = 0
  private var earlyRampActive = false
  private var invalidSensorTicks = 0
  private var lastTempF: Double = 0
  private var risingWhileMaxTicks = 0
  private(set) var lastCommand: FanCommand = .systemAuto
  private(set) var lastSmoothedF: Double = 0
  private(set) var holdingManual = false

  /// Called when hard limit is crossed / rising under 100%.
  var onHardLimit: ((Double) -> Void)?
  var onRisingAtMax: ((Double) -> Void)?

  /// Sensor failure long enough to release fans.
  var onSensorLost: (() -> Void)?

  func reset() {
    smoother.reset()
    highLoadTicks = 0
    lowLoadTicks = 0
    earlyRampActive = false
    invalidSensorTicks = 0
    lastTempF = 0
    risingWhileMaxTicks = 0
    lastCommand = .systemAuto
    holdingManual = false
  }

  /// Evaluate one 1 Hz metrics sample. Returns the fan command to apply.
  func evaluate(_ m: LiveMetrics) -> FanCommand {
    let tempC = m.displayTemp
    guard tempC > 1 else {
      invalidSensorTicks += 1
      if invalidSensorTicks >= 3 {
        lastCommand = .systemAuto
        holdingManual = false
        onSensorLost?()
      }
      return .systemAuto
    }
    invalidSensorTicks = 0

    let tempF = tempC * 9 / 5 + 32
    let smoothed = smoother.push(tempF)
    lastSmoothedF = smoothed

    let full = AppSettings.fullSpeedF
    let hard = AppSettings.hardLimitF
    let rampStart = AppSettings.rampStartF

    // High-load early ramp: ≥80% CPU or GPU for 5s → floor 55% (not 70%) so
    // temperature can still pull the target up/down through the linear band.
    let high = m.cpuUsage >= 0.80 || m.gpuUsage >= 0.80
    if high {
      highLoadTicks += 1
      lowLoadTicks = 0
      if highLoadTicks >= 5 { earlyRampActive = true }
    } else {
      highLoadTicks = 0
      lowLoadTicks += 1
      if lowLoadTicks >= 30 { earlyRampActive = false }
    }

    // Curve tracks temperature: 40% @ rampStart → 100% @ fullSpeed.
    var cmd = FanCurve.targetLevel(
      smoothedTempF: smoothed,
      rampStartF: rampStart,
      fullSpeedF: full
    )

    if earlyRampActive {
      switch cmd {
      case .systemAuto:
        cmd = .manual(level: 0.55)
      case .manual(let level):
        cmd = .manual(level: max(level, 0.55))
      }
    }

    // Hard limit only: force 100% + alert (fullSpeed already means 100% on the curve).
    if smoothed >= hard || tempF >= hard {
      cmd = .manual(level: 1.0)
      onHardLimit?(smoothed)
    }

    // Rising while already at 100%.
    if case .manual(let level) = cmd, level >= 0.999 {
      if lastTempF > 0, tempF > lastTempF + 0.3 {
        risingWhileMaxTicks += 1
      } else if tempF <= lastTempF {
        risingWhileMaxTicks = 0
      }
      if risingWhileMaxTicks >= 5 {
        onRisingAtMax?(tempF)
        risingWhileMaxTicks = 0
      }
    } else {
      risingWhileMaxTicks = 0
    }

    lastTempF = tempF
    lastCommand = cmd
    holdingManual = {
      if case .manual = cmd { return true }
      return false
    }()
    return cmd
  }
}
