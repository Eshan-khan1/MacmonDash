import AppKit
import ServiceManagement

/// Persisted preferences for MacmonDash.
enum AppSettings {
  private static let defaults = UserDefaults.standard
  private static let tempUnitKey = "TempUnit"
  private static let fanModeKey = "FanControlMode"
  private static let fullSpeedFKey = "FanFullSpeedF"
  private static let hardLimitFKey = "FanHardLimitF"

  enum TempUnit: String {
    case fahrenheit
    case celsius
  }

  enum FanControlMode: String {
    case manual
    case auto
  }

  static var tempUnit: TempUnit {
    get {
      if let raw = defaults.string(forKey: tempUnitKey), let u = TempUnit(rawValue: raw) {
        return u
      }
      return .fahrenheit
    }
    set { defaults.set(newValue.rawValue, forKey: tempUnitKey) }
  }

  static var fanControlMode: FanControlMode {
    get {
      if let raw = defaults.string(forKey: fanModeKey), let m = FanControlMode(rawValue: raw) {
        return m
      }
      // Thermal curve on by default — Manual only when the user chooses it.
      return .auto
    }
    set { defaults.set(newValue.rawValue, forKey: fanModeKey) }
  }

  /// One-shot: flip existing installs that still have the old Manual default onto Auto.
  static func migrateFanModeToAutoIfNeeded() {
    let flag = "FanControlModeMigratedAutoV1"
    guard !defaults.bool(forKey: flag) else { return }
    defaults.set(true, forKey: flag)
    // Only upgrade the implicit/old Manual default — leave an explicit future Manual choice alone
    // after this migration has run once.
    if defaults.string(forKey: fanModeKey) == FanControlMode.manual.rawValue
      || defaults.string(forKey: fanModeKey) == nil {
      fanControlMode = .auto
    }
  }

  /// Old defaults (full=124, hard=130) pinned fans at 100% whenever package sat ~126–130°F.
  /// Widen once so the linear band covers typical Apple Silicon package temps.
  static func migrateWiderFanCurveIfNeeded() {
    let flag = "FanCurveWiderMigratedV1"
    guard !defaults.bool(forKey: flag) else { return }
    defaults.set(true, forKey: flag)
    let full = defaults.object(forKey: fullSpeedFKey) as? Double
    let hard = defaults.object(forKey: hardLimitFKey) as? Double
    // Only rewrite the original shipping defaults (or unset).
    if full == nil || full == 124 {
      fullSpeedF = 140
    }
    if hard == nil || hard == 130 {
      hardLimitF = 150
    }
  }

  /// °F at which the auto curve reaches 100% (default 140).
  /// Linear band is rampStartF…fullSpeedF (40%→100%). Above this → hold 100%.
  static var fullSpeedF: Double {
    get {
      let v = defaults.object(forKey: fullSpeedFKey) as? Double ?? 140
      return min(max(v, 101), 200)
    }
    set { defaults.set(min(max(newValue, 101), 200), forKey: fullSpeedFKey) }
  }

  /// °F hard ceiling — force 100% + notify (default 150).
  static var hardLimitF: Double {
    get {
      let v = defaults.object(forKey: hardLimitFKey) as? Double ?? 150
      return min(max(v, fullSpeedF + 1), 220)
    }
    set { defaults.set(min(max(newValue, fullSpeedF + 1), 220), forKey: hardLimitFKey) }
  }

  /// Fixed ramp-start for the linear curve (°F).
  static let rampStartF: Double = 100

  static var openAtLogin: Bool {
    get {
      SMAppService.mainApp.status == .enabled
    }
    set {
      do {
        if newValue {
          try SMAppService.mainApp.register()
        } else {
          try SMAppService.mainApp.unregister()
        }
      } catch {
        // Registration can fail outside a proper .app bundle (swift run).
      }
    }
  }

  /// Format a Celsius probe for display per the user’s unit preference.
  static func formatTemp(_ celsius: Double, decimals: Int = 1) -> String {
    let v: Double
    let suffix: String
    switch tempUnit {
    case .fahrenheit:
      v = celsius * 9 / 5 + 32
      suffix = "°F"
    case .celsius:
      v = celsius
      suffix = "°C"
    }
    return String(format: "%.\(decimals)f%@", v, suffix)
  }

  static func formatTempShort(_ celsius: Double) -> String {
    let v: Double
    switch tempUnit {
    case .fahrenheit: v = celsius * 9 / 5 + 32
    case .celsius: v = celsius
    }
    return "\(Int(v.rounded()))°"
  }

  /// Sparkline scale floor in display units (°F 194 / °C 90).
  static var tempGraphFloor: Double {
    tempUnit == .fahrenheit ? 194 : 90
  }

  static func displayValue(fromCelsius celsius: Double) -> Double {
    switch tempUnit {
    case .fahrenheit: return celsius * 9 / 5 + 32
    case .celsius: return celsius
    }
  }
}

/// Gear control covering macmon’s right-aligned version on the top border.
final class SettingsGearButton: NSView {
  var onClick: (() -> Void)?
  var font: NSFont = .monospacedSystemFont(ofSize: 12, weight: .regular)
  var baselineOffset: CGFloat = 3
  private var hovered = false { didSet { needsDisplay = true } }
  private var tracking: NSTrackingArea?

  /// Cells covered — hides “macmon v0.7.2”.
  static let widthInCells = 14

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = false
    autoresizingMask = []
    toolTip = "Settings"
  }

  required init?(coder: NSCoder) { fatalError() }

  override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
  override func cursorUpdate(with event: NSEvent) { NSCursor.pointingHand.set() }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let t = tracking { removeTrackingArea(t) }
    let t = NSTrackingArea(
      rect: bounds,
      options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
      owner: self
    )
    addTrackingArea(t)
    tracking = t
  }

  override func mouseEntered(with event: NSEvent) { hovered = true }
  override func mouseExited(with event: NSEvent) { hovered = false }
  override func mouseDown(with event: NSEvent) {}
  override func mouseUp(with event: NSEvent) {
    guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
    onClick?()
  }

  override func draw(_ dirtyRect: NSRect) {
    tuiBackground.setFill()
    bounds.fill()

    let accent = tuiGreen.withAlphaComponent(hovered ? 1 : 0.85)
    let side = min(bounds.height - 2, bounds.width * 0.35, 14)
    let gearRect = NSRect(
      x: bounds.maxX - side - 2,
      y: bounds.minY + (bounds.height - side) / 2,
      width: side,
      height: side
    )
    drawGear(in: gearRect, color: accent)

    let label = "Settings"
    let attrs: [NSAttributedString.Key: Any] = [
      .font: font,
      .foregroundColor: accent,
    ]
    let s = NSAttributedString(string: label, attributes: attrs)
    let size = s.size()
    let x = max(bounds.minX + 2, gearRect.minX - size.width - 6)
    let y = bounds.minY + baselineOffset
    s.draw(at: NSPoint(x: x, y: y))
  }

  private func drawGear(in rect: NSRect, color: NSColor) {
    let cx = rect.midX
    let cy = rect.midY
    let outer = min(rect.width, rect.height) / 2
    let inner = outer * 0.62
    let hole = outer * 0.28
    let teeth = 8
    let path = NSBezierPath()
    for i in 0..<teeth {
      let a0 = Double(i) / Double(teeth) * .pi * 2 - .pi / 2
      let a1 = a0 + (.pi / Double(teeth))
      let aMid = (a0 + a1) / 2
      let tooth = outer
      let valley = inner
      if i == 0 {
        path.move(to: NSPoint(x: cx + CGFloat(cos(a0)) * valley, y: cy + CGFloat(sin(a0)) * valley))
      }
      path.line(to: NSPoint(x: cx + CGFloat(cos(a0 + 0.08)) * tooth, y: cy + CGFloat(sin(a0 + 0.08)) * tooth))
      path.line(to: NSPoint(x: cx + CGFloat(cos(aMid)) * tooth, y: cy + CGFloat(sin(aMid)) * tooth))
      path.line(to: NSPoint(x: cx + CGFloat(cos(a1 - 0.08)) * tooth, y: cy + CGFloat(sin(a1 - 0.08)) * tooth))
      path.line(to: NSPoint(x: cx + CGFloat(cos(a1)) * valley, y: cy + CGFloat(sin(a1)) * valley))
    }
    path.close()
    color.setFill()
    path.fill()
    // Hub hole
    let holePath = NSBezierPath(ovalIn: NSRect(x: cx - hole, y: cy - hole, width: hole * 2, height: hole * 2))
    tuiBackground.setFill()
    holePath.fill()
  }
}

/// Modal settings panel (dark TUI-adjacent chrome).
final class SettingsPanelController: NSWindowController, NSWindowDelegate {
  private var unitPop: NSPopUpButton!
  private var modePop: NSPopUpButton!
  private var fullSpeedField: NSTextField!
  private var hardLimitField: NSTextField!
  private var loginCheck: NSButton!
  private var trackingStatusLabel: NSTextField!
  private var trackingDetailLabel: NSTextField!
  private var trackingPathLabel: NSTextField!
  private var trackingPulse: NSView!
  private var statusTimer: Timer?
  private var onApply: (() -> Void)?

  convenience init(onApply: @escaping () -> Void) {
    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 420, height: 400),
      styleMask: [.titled, .closable],
      backing: .buffered,
      defer: false
    )
    panel.title = "MacmonDash Settings"
    panel.isFloatingPanel = true
    panel.level = .floating
    panel.backgroundColor = tuiBackground
    panel.isReleasedWhenClosed = false
    self.init(window: panel)
    self.onApply = onApply
    panel.delegate = self
    buildUI(in: panel)
  }

  deinit {
    statusTimer?.invalidate()
  }

  private func buildUI(in panel: NSPanel) {
    let root = NSView(frame: panel.contentView?.bounds ?? .zero)
    root.autoresizingMask = [.width, .height]
    root.wantsLayer = true
    root.layer?.backgroundColor = tuiBackground.cgColor
    panel.contentView = root

    func label(_ text: String, y: CGFloat) -> NSTextField {
      let l = NSTextField(labelWithString: text)
      l.textColor = tuiText
      l.font = NSFont.systemFont(ofSize: 13)
      l.frame = NSRect(x: 24, y: y, width: 160, height: 20)
      root.addSubview(l)
      return l
    }

    // --- Hardware tracking status (always on) ---
    let trackBox = NSView(frame: NSRect(x: 20, y: 300, width: 380, height: 78))
    trackBox.wantsLayer = true
    trackBox.layer?.backgroundColor = tuiGreen.withAlphaComponent(0.08).cgColor
    trackBox.layer?.cornerRadius = 6
    trackBox.layer?.borderWidth = 1
    trackBox.layer?.borderColor = tuiGreen.withAlphaComponent(0.35).cgColor
    root.addSubview(trackBox)

    trackingPulse = NSView(frame: NSRect(x: 12, y: 54, width: 10, height: 10))
    trackingPulse.wantsLayer = true
    trackingPulse.layer?.cornerRadius = 5
    trackingPulse.layer?.backgroundColor = tuiGreen.cgColor
    trackBox.addSubview(trackingPulse)

    trackingStatusLabel = NSTextField(labelWithString: "Hardware tracking ACTIVE")
    trackingStatusLabel.textColor = tuiGreen
    trackingStatusLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
    trackingStatusLabel.frame = NSRect(x: 28, y: 50, width: 340, height: 18)
    trackBox.addSubview(trackingStatusLabel)

    trackingDetailLabel = NSTextField(wrappingLabelWithString: "")
    trackingDetailLabel.textColor = tuiText.withAlphaComponent(0.85)
    trackingDetailLabel.font = NSFont.systemFont(ofSize: 11)
    trackingDetailLabel.frame = NSRect(x: 12, y: 22, width: 356, height: 28)
    trackingDetailLabel.maximumNumberOfLines = 2
    trackBox.addSubview(trackingDetailLabel)

    trackingPathLabel = NSTextField(labelWithString: "")
    trackingPathLabel.textColor = tuiText.withAlphaComponent(0.5)
    trackingPathLabel.font = NSFont.monospacedSystemFont(ofSize: 9, weight: .regular)
    trackingPathLabel.frame = NSRect(x: 12, y: 6, width: 356, height: 14)
    trackingPathLabel.lineBreakMode = .byTruncatingMiddle
    trackBox.addSubview(trackingPathLabel)

    _ = label("Fan control", y: 268)
    modePop = NSPopUpButton(frame: NSRect(x: 190, y: 264, width: 200, height: 26), pullsDown: false)
    modePop.addItems(withTitles: ["Manual (sliders)", "Auto (thermal curve)"])
    modePop.selectItem(at: AppSettings.fanControlMode == .auto ? 1 : 0)
    root.addSubview(modePop)

    _ = label("Full speed (°F)", y: 232)
    fullSpeedField = NSTextField(string: String(format: "%.0f", AppSettings.fullSpeedF))
    fullSpeedField.frame = NSRect(x: 190, y: 230, width: 80, height: 24)
    fullSpeedField.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
    root.addSubview(fullSpeedField)
    let fullHint = NSTextField(labelWithString: "100% at this °F")
    fullHint.textColor = tuiText.withAlphaComponent(0.5)
    fullHint.font = NSFont.systemFont(ofSize: 11)
    fullHint.frame = NSRect(x: 280, y: 232, width: 120, height: 18)
    root.addSubview(fullHint)

    _ = label("Hard limit (°F)", y: 196)
    hardLimitField = NSTextField(string: String(format: "%.0f", AppSettings.hardLimitF))
    hardLimitField.frame = NSRect(x: 190, y: 194, width: 80, height: 24)
    hardLimitField.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
    root.addSubview(hardLimitField)
    let hardHint = NSTextField(labelWithString: "force 100% + alert")
    hardHint.textColor = tuiText.withAlphaComponent(0.5)
    hardHint.font = NSFont.systemFont(ofSize: 11)
    hardHint.frame = NSRect(x: 280, y: 196, width: 130, height: 18)
    root.addSubview(hardHint)

    _ = label("Temperature unit", y: 160)
    unitPop = NSPopUpButton(frame: NSRect(x: 190, y: 156, width: 200, height: 26), pullsDown: false)
    unitPop.addItems(withTitles: ["Fahrenheit (°F)", "Celsius (°C)"])
    unitPop.selectItem(at: AppSettings.tempUnit == .fahrenheit ? 0 : 1)
    root.addSubview(unitPop)

    loginCheck = NSButton(
      checkboxWithTitle: "Open at login (menu bar)",
      target: nil,
      action: nil
    )
    loginCheck.frame = NSRect(x: 24, y: 118, width: 280, height: 22)
    loginCheck.state = AppSettings.openAtLogin ? .on : .off
    loginCheck.contentTintColor = tuiGreen
    root.addSubview(loginCheck)

    let reveal = NSButton(title: "Show training folder", target: self, action: #selector(revealTrainingFolder))
    reveal.bezelStyle = .rounded
    reveal.frame = NSRect(x: 24, y: 72, width: 160, height: 28)
    root.addSubview(reveal)

    let save = NSButton(title: "Save", target: self, action: #selector(saveClicked))
    save.bezelStyle = .rounded
    save.frame = NSRect(x: 300, y: 24, width: 90, height: 28)
    save.keyEquivalent = "\r"
    root.addSubview(save)

    let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelClicked))
    cancel.bezelStyle = .rounded
    cancel.frame = NSRect(x: 200, y: 24, width: 90, height: 28)
    cancel.keyEquivalent = "\u{1b}"
    root.addSubview(cancel)

    refreshTrackingStatus()
  }

  private func startStatusTimer() {
    statusTimer?.invalidate()
    statusTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
      self?.refreshTrackingStatus()
    }
    if let statusTimer {
      RunLoop.main.add(statusTimer, forMode: .common)
    }
  }

  private func refreshTrackingStatus() {
    let s = MetricsLogger.trackingStatus()
    trackingStatusLabel.stringValue = s.active
      ? "Hardware tracking ACTIVE"
      : "Hardware tracking OFF"
    trackingStatusLabel.textColor = s.active ? tuiGreen : NSColor.systemOrange

    let ago: String = {
      guard let last = s.lastAt else { return "waiting for first sample…" }
      let sec = max(0, Int(Date().timeIntervalSince(last)))
      if sec <= 1 { return "last sample just now" }
      return "last sample \(sec)s ago"
    }()
    trackingDetailLabel.stringValue =
      "Recording every tick: PMU package temps, fans, CPU/GPU load & power, battery, fan commands.  \(s.samples) total samples · \(ago)"
    trackingPathLabel.stringValue = "~/Library/Logs/MacmonDash/thermal_samples.jsonl"

    // Pulse the indicator when samples are flowing.
    let fresh = s.lastAt.map { Date().timeIntervalSince($0) < 2.5 } ?? false
    trackingPulse.layer?.backgroundColor = (s.active && fresh)
      ? tuiGreen.cgColor
      : tuiGreen.withAlphaComponent(0.35).cgColor
    trackingPulse.alphaValue = fresh ? 1 : 0.55
  }

  @objc private func revealTrainingFolder() {
    let dir = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Logs/MacmonDash", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    NSWorkspace.shared.open(dir)
  }

  @objc private func saveClicked() {
    AppSettings.tempUnit = unitPop.indexOfSelectedItem == 0 ? .fahrenheit : .celsius
    AppSettings.fanControlMode = modePop.indexOfSelectedItem == 1 ? .auto : .manual
    if let full = Double(fullSpeedField.stringValue.trimmingCharacters(in: .whitespaces)) {
      AppSettings.fullSpeedF = full
    }
    if let hard = Double(hardLimitField.stringValue.trimmingCharacters(in: .whitespaces)) {
      AppSettings.hardLimitF = max(hard, AppSettings.fullSpeedF + 1)
    }
    let wantLogin = loginCheck.state == .on
    if wantLogin != AppSettings.openAtLogin {
      AppSettings.openAtLogin = wantLogin
    }
    onApply?()
    window?.close()
  }

  @objc private func cancelClicked() {
    window?.close()
  }

  func windowWillClose(_ notification: Notification) {
    statusTimer?.invalidate()
    statusTimer = nil
  }

  func show(relativeTo window: NSWindow?) {
    refreshTrackingStatus()
    startStatusTimer()
    if let window {
      self.window?.center()
      window.addChildWindow(self.window!, ordered: .above)
      self.window?.makeKeyAndOrderFront(nil)
    } else {
      self.window?.center()
      self.window?.makeKeyAndOrderFront(nil)
    }
    NSApp.activate(ignoringOtherApps: true)
  }
}
