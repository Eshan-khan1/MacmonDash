import Foundation
import Darwin
import MacmonDashCore

/// Control / auto-controller snapshot attached to each training sample.
struct HardwareTrackContext: Equatable {
  var mode: AppSettings.FanControlMode
  var command: FanCommand
  var smoothedTempF: Double
  /// Explicit commanded levels when known (mirrors sliders / auto target).
  var targetLevel0: Double?
  var targetLevel1: Double?
}

/// Always-on hardware tracker for LLM training.
///
/// Writes under `~/Library/Logs/MacmonDash/`:
/// - `thermal_samples.jsonl` — one JSON object per tick (observation + teacher label + SFT messages)
/// - `metrics.csv` — flat CSV for spreadsheets / debugging
///
/// Temperatures: **PMU TP\*s** (package CPU/system) and **PMU TP\*g** (package GPU)
/// from `TempProbe` are the authoritative sensors (`package_cpu_c` / `package_gpu_c`).
enum MetricsLogger {
  private static let queue = DispatchQueue(label: "com.local.macmondash.metrics-log", qos: .utility)
  private static let iso: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
  }()

  private static let schema = "macmondash.thermal.v1"
  private static var machineCache: [String: Any]?
  private static let machineLock = NSLock()
  private static var samplesWritten: UInt64 = 0
  private static var lastSampleAt: Date?
  /// True after `samplesWritten` has been seeded from the on-disk JSONL.
  private static var seededFromDisk = false

  /// Always on while the app runs — every metrics tick is recorded.
  static var isTrackingActive: Bool { true }

  private static var logDir: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Logs/MacmonDash", isDirectory: true)
  }

  private static var jsonlURL: URL { logDir.appendingPathComponent("thermal_samples.jsonl") }
  private static var csvURL: URL { logDir.appendingPathComponent("metrics.csv") }
  private static var readmeURL: URL { logDir.appendingPathComponent("DATASET.md") }

  /// Snapshot for the Settings UI — sample count is the full JSONL total (survives relaunch).
  static func trackingStatus() -> (
    active: Bool,
    samples: UInt64,
    lastAt: Date?,
    jsonlPath: String,
    csvPath: String
  ) {
    queue.sync {
      seedCountFromDiskIfNeeded()
      return (
        true,
        samplesWritten,
        lastSampleAt,
        jsonlURL.path,
        csvURL.path
      )
    }
  }

  /// Primary entry: metrics + optional control context for labeled training rows.
  static func append(_ m: LiveMetrics, context: HardwareTrackContext? = nil) {
    queue.async {
      ensureDir()
      seedCountFromDiskIfNeeded()
      writeReadmeIfNeeded()
      appendJSONL(m, context: context)
      appendCSV(m, context: context)
      samplesWritten &+= 1
      lastSampleAt = Date()
    }
  }

  /// Count existing JSONL lines once so Settings shows the real dataset size after relaunch.
  private static func seedCountFromDiskIfNeeded() {
    guard !seededFromDisk else { return }
    seededFromDisk = true
    let path = jsonlURL.path
    guard FileManager.default.fileExists(atPath: path),
          let handle = try? FileHandle(forReadingFrom: jsonlURL)
    else { return }
    defer { try? handle.close() }
    var count: UInt64 = 0
    while true {
      let chunk = handle.readData(ofLength: 256 * 1024)
      if chunk.isEmpty { break }
      count += UInt64(chunk.reduce(into: 0) { n, b in if b == 0x0A { n += 1 } })
    }
    samplesWritten = count
    if let mod = try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date {
      lastSampleAt = mod
    }
  }

  // MARK: - JSONL (LLM training)

  private static func appendJSONL(_ m: LiveMetrics, context: HardwareTrackContext?) {
    let ts = iso.string(from: Date())
    let machine = machineInfo()
    let ctx = context ?? HardwareTrackContext(
      mode: AppSettings.fanControlMode,
      command: .systemAuto,
      smoothedTempF: m.displayTemp > 1 ? m.displayTemp * 9 / 5 + 32 : 0,
      targetLevel0: nil,
      targetLevel1: nil
    )

    let hotC = m.displayTemp
    let hotF = hotC > 1 ? hotC * 9 / 5 + 32 : 0
    let smoothed = ctx.smoothedTempF > 0 ? ctx.smoothedTempF : hotF

    // Teacher label = rule-based curve (what we want the LLM to learn to imitate / improve on).
    let teacher = FanCurve.targetLevel(
      smoothedTempF: smoothed,
      rampStartF: AppSettings.rampStartF,
      fullSpeedF: AppSettings.fullSpeedF
    )
    // Hard-limit override in the label so training data never recommends less than 100% above ceiling.
    let labelCmd: FanCommand = {
      if smoothed >= AppSettings.hardLimitF || hotF >= AppSettings.hardLimitF {
        return .manual(level: 1.0)
      }
      return teacher
    }()

    var fansArr: [[String: Any]] = []
    for (i, f) in m.fans.enumerated() {
      let livePct = f.maxRpm > 0 ? Double(f.rpm) / Double(f.maxRpm) : 0
      var row: [String: Any] = [
        "index": i,
        "name": f.name,
        "rpm": f.rpm,
        "max_rpm": f.maxRpm,
        "pct_live": round4(livePct),
        "sensor": "SMC_F\(i)Ac",
      ]
      let tgt = i == 0 ? ctx.targetLevel0 : ctx.targetLevel1
      if let tgt { row["pct_target"] = round4(tgt) }
      fansArr.append(row)
    }

    let sensors: [String: Any] = [
      // Authoritative Apple Silicon package probes (IOHID / PMU).
      "package_cpu_c": round3(m.packageS),
      "package_cpu_f": round2(cToF(m.packageS)),
      "package_cpu_sensor": "PMU_TP*s",
      "package_gpu_c": round3(m.packageG),
      "package_gpu_f": round2(cToF(m.packageG)),
      "package_gpu_sensor": "PMU_TP*g",
      "package_hot_c": round3(hotC),
      "package_hot_f": round2(hotF),
      "battery_c": round3(m.batteryTemp),
      "battery_f": round2(cToF(m.batteryTemp)),
      "battery_sensor": "gas_gauge_battery",
      // Secondary macmon averages (not used for control decisions).
      "macmon_cpu_temp_c": round3(m.cpuTemp),
      "macmon_gpu_temp_c": round3(m.gpuTemp),
      "cpu_usage": round4(m.cpuUsage),
      "gpu_usage": round4(m.gpuUsage),
      "cpu_power_w": round3(m.cpuPower),
      "gpu_power_w": round3(m.gpuPower),
      "ane_power_w": round3(m.anePower),
      "sys_power_w": round3(m.sysPower),
      "all_power_w": round3(m.allPower),
    ]

    let (cmdStr, levelVal): (String, Any) = {
      switch ctx.command {
      case .systemAuto: return ("system_auto", NSNull())
      case .manual(let level): return ("manual", round4(level))
      }
    }()

    let (labelCmdStr, labelLevel): (String, Any) = {
      switch labelCmd {
      case .systemAuto: return ("system_auto", NSNull())
      case .manual(let level): return ("manual", round4(level))
      }
    }()

    let control: [String: Any] = [
      "mode": ctx.mode == .auto ? "auto" : "manual",
      "command": cmdStr,
      "target_level": levelVal,
      "smoothed_temp_f": round2(smoothed),
    ]

    let label: [String: Any] = [
      "recommended_command": labelCmdStr,
      "recommended_level": labelLevel,
      "ramp_start_f": AppSettings.rampStartF,
      "full_speed_f": AppSettings.fullSpeedF,
      "hard_limit_f": AppSettings.hardLimitF,
      "policy": "fan_curve_v1",
    ]

    // Chat SFT pair — ready for instruction-tuned LLMs.
    let userPrompt = buildUserPrompt(sensors: sensors, fans: fansArr, machine: machine)
    let assistantJSON: [String: Any] = [
      "command": labelCmdStr,
      "level": labelLevel is NSNull ? NSNull() : labelLevel,
    ]
    let assistantText = jsonString(assistantJSON) ?? "{\"command\":\"system_auto\",\"level\":null}"

    let record: [String: Any] = [
      "schema": schema,
      "ts": ts,
      "machine": machine,
      "sensors": sensors,
      "fans": fansArr,
      "control": control,
      "label": label,
      "messages": [
        [
          "role": "system",
          "content": """
            You are a Mac fan controller. Given hardware sensor readings, choose fan policy.
            Reply with ONLY compact JSON: {"command":"system_auto"} or {"command":"manual","level":0.0-1.0}.
            level is fraction of max RPM. Prefer system_auto below 100°F package temp.
            Ramp 40%→100% from 100°F to full_speed_f. Use 100% at/above full_speed_f or hard_limit_f.
            Never exceed 1.0. Never go below 0.4 when commanding manual.
            """,
        ],
        ["role": "user", "content": userPrompt],
        ["role": "assistant", "content": assistantText],
      ],
    ]

    if let line = jsonString(record) {
      appendLine(line + "\n", to: jsonlURL)
    }
  }

  private static func buildUserPrompt(
    sensors: [String: Any],
    fans: [[String: Any]],
    machine: [String: Any]
  ) -> String {
    let chip = machine["chip"] as? String ?? "Apple Silicon"
    let hotF = sensors["package_hot_f"] as? Double ?? 0
    let cpuC = sensors["package_cpu_c"] as? Double ?? 0
    let gpuC = sensors["package_gpu_c"] as? Double ?? 0
    let cpuU = sensors["cpu_usage"] as? Double ?? 0
    let gpuU = sensors["gpu_usage"] as? Double ?? 0
    let cpuW = sensors["cpu_power_w"] as? Double ?? 0
    let gpuW = sensors["gpu_power_w"] as? Double ?? 0
    let sysW = sensors["sys_power_w"] as? Double ?? 0
    var fanDesc: [String] = []
    for f in fans {
      let i = f["index"] as? Int ?? 0
      let rpm = f["rpm"] as? Int ?? 0
      let maxR = f["max_rpm"] as? Int ?? 0
      let pct = f["pct_live"] as? Double ?? 0
      fanDesc.append("fan\(i)=\(rpm)/\(maxR)rpm (\(Int(pct * 100))%)")
    }
    let fansStr = fanDesc.isEmpty ? "no fans" : fanDesc.joined(separator: ", ")
    return """
      Machine: \(chip). Limits: ramp_start=\(Int(AppSettings.rampStartF))°F full=\(Int(AppSettings.fullSpeedF))°F hard=\(Int(AppSettings.hardLimitF))°F.
      Package sensors (PMU): CPU \(String(format: "%.1f", cpuC))°C / GPU \(String(format: "%.1f", gpuC))°C → hot \(String(format: "%.1f", hotF))°F.
      Load: CPU \(String(format: "%.0f", cpuU * 100))% GPU \(String(format: "%.0f", gpuU * 100))%. Power: CPU \(String(format: "%.1f", cpuW))W GPU \(String(format: "%.1f", gpuW))W sys \(String(format: "%.1f", sysW))W.
      Fans: \(fansStr).
      Choose fan command.
      """
  }

  // MARK: - CSV (debug / spreadsheets)

  private static func appendCSV(_ m: LiveMetrics, context: HardwareTrackContext?) {
    let needsHeader = !FileManager.default.fileExists(atPath: csvURL.path)
    let rpm0 = m.fans.count > 0 ? m.fans[0].rpm : 0
    let rpm1 = m.fans.count > 1 ? m.fans[1].rpm : 0
    let max0 = m.fans.count > 0 ? m.fans[0].maxRpm : 0
    let max1 = m.fans.count > 1 ? m.fans[1].maxRpm : 0
    let mode = context?.mode == .auto ? "auto" : (context != nil ? "manual" : AppSettings.fanControlMode == .auto ? "auto" : "manual")
    let tgt: String = {
      if case .manual(let l) = context?.command { return String(format: "%.3f", l) }
      return ""
    }()
    var line = ""
    if needsHeader {
      line += "timestamp,package_cpu_c,package_gpu_c,package_hot_f,battery_c,fan0_rpm,fan0_max,fan1_rpm,fan1_max,cpu_usage,gpu_usage,cpu_power_w,gpu_power_w,sys_power_w,mode,target_level\n"
    }
    line += String(
      format: "%@,%.3f,%.3f,%.2f,%.3f,%d,%d,%d,%d,%.4f,%.4f,%.3f,%.3f,%.3f,%@,%@\n",
      iso.string(from: Date()),
      m.packageS, m.packageG, cToF(m.displayTemp), m.batteryTemp,
      rpm0, max0, rpm1, max1,
      m.cpuUsage, m.gpuUsage,
      m.cpuPower, m.gpuPower, m.sysPower,
      mode, tgt
    )
    guard let data = line.data(using: .utf8) else { return }
    if needsHeader {
      try? data.write(to: csvURL, options: .atomic)
    } else {
      appendData(data, to: csvURL)
    }
  }

  // MARK: - Machine metadata

  private static func machineInfo() -> [String: Any] {
    machineLock.lock()
    if let cached = machineCache {
      machineLock.unlock()
      return cached
    }
    // Fast path first (no system_profiler) so the first JSONL lines aren't blocked.
    var info: [String: Any] = [
      "os": ProcessInfo.processInfo.operatingSystemVersionString,
      "chip": "Apple Silicon",
    ]
    var size: size_t = 0
    sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
    if size > 1 {
      var buf = [CChar](repeating: 0, count: Int(size))
      sysctlbyname("machdep.cpu.brand_string", &buf, &size, nil, 0)
      let brand = String(cString: buf)
      if !brand.isEmpty { info["cpu_brand"] = brand }
    }
    var memSize: UInt64 = 0
    var memLen = MemoryLayout<UInt64>.size
    sysctlbyname("hw.memsize", &memSize, &memLen, nil, 0)
    if memSize > 0 {
      info["memory_gb"] = Int((Double(memSize) / 1_073_741_824).rounded())
    }
    machineCache = info
    machineLock.unlock()

    // Enrich chip / model off the critical path.
    DispatchQueue.global(qos: .utility).async {
      guard let json = profilerHardware(),
            let hw = (json["SPHardwareDataType"] as? [[String: Any]])?.first
      else { return }
      machineLock.lock()
      defer { machineLock.unlock() }
      var next = machineCache ?? info
      if let chip = hw["chip_type"] as? String, !chip.isEmpty { next["chip"] = chip }
      if let model = hw["machine_model"] as? String { next["model"] = model }
      if let proc = hw["number_processors"] as? String { next["processors"] = proc }
      machineCache = next
    }
    return info
  }

  private static func profilerHardware() -> [String: Any]? {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
    task.arguments = ["SPHardwareDataType", "-json"]
    let out = Pipe()
    task.standardOutput = out
    task.standardError = FileHandle.nullDevice
    do { try task.run() } catch { return nil }
    task.waitUntilExit()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }

  // MARK: - File helpers

  private static func ensureDir() {
    let fm = FileManager.default
    if !fm.fileExists(atPath: logDir.path) {
      try? fm.createDirectory(at: logDir, withIntermediateDirectories: true)
    }
  }

  private static func writeReadmeIfNeeded() {
    let fm = FileManager.default
    guard !fm.fileExists(atPath: readmeURL.path) else { return }
    let text = """
      # MacmonDash thermal dataset

      ## Files
      - `thermal_samples.jsonl` — **primary LLM training file** (one JSON object per line)
      - `metrics.csv` — flat export for spreadsheets

      ## Schema (`schema`: `macmondash.thermal.v1`)
      - `sensors.package_cpu_*` — PMU TP*s (package CPU / system), °C and °F
      - `sensors.package_gpu_*` — PMU TP*g (package GPU), °C and °F
      - `sensors.package_hot_*` — max(package CPU, package GPU) — control input
      - `fans[]` — SMC live RPM / max RPM per fan
      - `control` — what the app actually commanded this tick
      - `label` — teacher policy (`fan_curve_v1`) for supervised learning
      - `messages` — chat SFT triple (system / user / assistant) for instruction-tuned LLMs

      ## Training tip
      Fine-tune on `messages`, or train a small policy head on `sensors` → `label.recommended_*`.
      Assistant output is always compact JSON: `{"command":"system_auto"}` or `{"command":"manual","level":0.4-1.0}`.
      """
    try? text.write(to: readmeURL, atomically: true, encoding: .utf8)
  }

  private static func appendLine(_ line: String, to url: URL) {
    guard let data = line.data(using: .utf8) else { return }
    appendData(data, to: url)
  }

  private static func appendData(_ data: Data, to url: URL) {
    let fm = FileManager.default
    if !fm.fileExists(atPath: url.path) {
      try? data.write(to: url, options: .atomic)
      return
    }
    guard let handle = try? FileHandle(forWritingTo: url) else { return }
    defer { try? handle.close() }
    _ = try? handle.seekToEnd()
    try? handle.write(contentsOf: data)
  }

  private static func jsonString(_ obj: Any) -> String? {
    guard JSONSerialization.isValidJSONObject(obj),
          let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
          let s = String(data: data, encoding: .utf8)
    else { return nil }
    return s
  }

  private static func cToF(_ c: Double) -> Double {
    let v = finite(c)
    guard v > 1 else { return 0 }
    return v * 9 / 5 + 32
  }

  /// JSONSerialization rejects NaN / Inf — clamp every numeric field.
  private static func finite(_ v: Double) -> Double {
    v.isFinite ? v : 0
  }

  private static func round2(_ v: Double) -> Double { (finite(v) * 100).rounded() / 100 }
  private static func round3(_ v: Double) -> Double { (finite(v) * 1000).rounded() / 1000 }
  private static func round4(_ v: Double) -> Double { (finite(v) * 10000).rounded() / 10000 }
}
