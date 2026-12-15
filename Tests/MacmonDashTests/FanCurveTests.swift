import XCTest
import MacmonDashCore

final class FanCurveTests: XCTestCase {
  func testBelowRampUsesSystemAuto() {
    let cmd = FanCurve.targetLevel(smoothedTempF: 99, fullSpeedF: 140)
    XCTAssertEqual(cmd, .systemAuto)
  }

  func testAtRampStartIsFortyPercent() {
    let cmd = FanCurve.targetLevel(smoothedTempF: 100, fullSpeedF: 140)
    guard case .manual(let level) = cmd else {
      return XCTFail("expected manual at 100°F")
    }
    XCTAssertEqual(level, 0.40, accuracy: 0.001)
  }

  func testMidpointLinear() {
    // 100 → 0.40, 140 → 1.00; midpoint 120 → 0.70
    let cmd = FanCurve.targetLevel(smoothedTempF: 120, fullSpeedF: 140)
    guard case .manual(let level) = cmd else {
      return XCTFail("expected manual at 120°F")
    }
    XCTAssertEqual(level, 0.70, accuracy: 0.01)
  }

  func test127TracksNotPinnedAtFull() {
    let cmd = FanCurve.targetLevel(smoothedTempF: 127, fullSpeedF: 140)
    guard case .manual(let level) = cmd else {
      return XCTFail("expected manual at 127°F")
    }
    XCTAssertEqual(level, 0.805, accuracy: 0.02)
  }

  func testFullSpeedAt140IsOneHundredPercent() {
    let cmd = FanCurve.targetLevel(smoothedTempF: 140, fullSpeedF: 140)
    guard case .manual(let level) = cmd else {
      return XCTFail("expected manual at 140°F")
    }
    XCTAssertEqual(level, 1.0, accuracy: 0.001)
  }

  func testAboveFullSpeedStaysAtOneHundredPercent() {
    let cmd = FanCurve.targetLevel(smoothedTempF: 150, fullSpeedF: 140)
    guard case .manual(let level) = cmd else {
      return XCTFail("expected manual at 150°F")
    }
    XCTAssertEqual(level, 1.0, accuracy: 0.001)
  }

  func testSmootherAveragesLastThree() {
    var s = TempSmoother(capacity: 3)
    _ = s.push(100)
    _ = s.push(110)
    let avg = s.push(120)
    XCTAssertEqual(avg, 110, accuracy: 0.001)
  }
}
