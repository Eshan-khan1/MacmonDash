import AppKit
import UserNotifications
import Darwin

/// macOS notifications for thermal safety events (deduped).
enum ThermalAlerts {
  private static let hardKey = "thermal.hard"
  private static let risingKey = "thermal.rising"
  private static var lastHard: Date = .distantPast
  private static var lastRising: Date = .distantPast
  private static let cooldown: TimeInterval = 5 * 60
  private static var authRequested = false

  static func requestAuthorizationIfNeeded() {
    guard !authRequested else { return }
    authRequested = true
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
  }

  static func hardLimitReached(tempF: Double) {
    requestAuthorizationIfNeeded()
    guard Date().timeIntervalSince(lastHard) >= cooldown else { return }
    lastHard = Date()
    post(
      id: hardKey,
      title: "MacmonDash — fans at 100%",
      body: String(format: "Package temperature reached %.0f°F (hard limit). Fans held at full speed.", tempF)
    )
  }

  static func risingAtMax(tempF: Double) {
    requestAuthorizationIfNeeded()
    guard Date().timeIntervalSince(lastRising) >= cooldown else { return }
    lastRising = Date()
    let app = topCPUProcessName() ?? "an unknown process"
    post(
      id: risingKey,
      title: "MacmonDash — temperature still rising",
      body: String(
        format: "Temps are climbing with fans at 100%% (now %.0f°F). Highest CPU use: %@.",
        tempF, app
      )
    )
  }

  private static func post(id: String, title: String, body: String) {
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    content.sound = .default
    let req = UNNotificationRequest(
      identifier: "\(id).\(Int(Date().timeIntervalSince1970))",
      content: content,
      trigger: nil
    )
    UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
  }

  /// Best-effort ranking via `proc_taskinfo` total user+system time.
  static func topCPUProcessName() -> String? {
    let me = ProcessInfo.processInfo.processIdentifier
    let procs = RamMemory.allProcesses().filter { $0.pid != me && $0.uid == getuid() }
    var bestName: String?
    var bestCPU: UInt64 = 0
    for p in procs {
      var info = proc_taskinfo()
      let sz = Int32(MemoryLayout<proc_taskinfo>.stride)
      let n = proc_pidinfo(p.pid, PROC_PIDTASKINFO, 0, &info, sz)
      guard n == sz else { continue }
      let cpu = info.pti_total_user &+ info.pti_total_system
      if cpu > bestCPU {
        bestCPU = cpu
        bestName = p.name
      }
    }
    return bestName
  }
}
