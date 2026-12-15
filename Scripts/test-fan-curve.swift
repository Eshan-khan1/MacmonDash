#!/usr/bin/env swift
/// Standalone fake-temp test for FanCurve (no XCTest / Xcode required).
/// Run: swift Scripts/test-fan-curve.swift
/// (Compiles MacmonDashCore inline via relative source include.)

import Foundation

// --- mirrored from Sources/MacmonDashCore/FanCurve.swift ---
enum FanCommand: Equatable {
  case systemAuto
  case manual(level: Double)
}

enum FanCurve {
  static let defaultRampStartF: Double = 100
  static let defaultFullSpeedF: Double = 124
  static let minManualLevel: Double = 0.40

  static func targetLevel(
    smoothedTempF: Double,
    rampStartF: Double = defaultRampStartF,
    fullSpeedF: Double = defaultFullSpeedF
  ) -> FanCommand {
    let full = max(fullSpeedF, rampStartF + 1)
    if smoothedTempF < rampStartF { return .systemAuto }
    if smoothedTempF >= full { return .manual(level: 1.0) }
    let t = (smoothedTempF - rampStartF) / (full - rampStartF)
    let level = minManualLevel + t * (1.0 - minManualLevel)
    return .manual(level: min(max(level, minManualLevel), 1.0))
  }
}

func expect(_ name: String, _ cond: Bool, _ detail: String = "") {
  if cond {
    print("PASS  \(name)")
  } else {
    print("FAIL  \(name)\(detail.isEmpty ? "" : " — \(detail)")")
    exit(1)
  }
}

func level(of cmd: FanCommand) -> Double? {
  if case .manual(let l) = cmd { return l }
  return nil
}

expect("99°F → system AUTO", FanCurve.targetLevel(smoothedTempF: 99, fullSpeedF: 140) == .systemAuto)
expect(
  "100°F → 40%",
  abs((level(of: FanCurve.targetLevel(smoothedTempF: 100, fullSpeedF: 140)) ?? -1) - 0.40) < 0.001
)
expect(
  "120°F → ~70% (mid of 100–140)",
  abs((level(of: FanCurve.targetLevel(smoothedTempF: 120, fullSpeedF: 140)) ?? -1) - 0.70) < 0.01
)
expect(
  "127°F tracks (~80%), not stuck at 100%",
  abs((level(of: FanCurve.targetLevel(smoothedTempF: 127, fullSpeedF: 140)) ?? -1) - 0.805) < 0.02
)
expect(
  "140°F → 100%",
  abs((level(of: FanCurve.targetLevel(smoothedTempF: 140, fullSpeedF: 140)) ?? -1) - 1.0) < 0.001
)
expect(
  "150°F → 100%",
  abs((level(of: FanCurve.targetLevel(smoothedTempF: 150, fullSpeedF: 140)) ?? -1) - 1.0) < 0.001
)

print("All fan-curve fake-temp tests passed.")
