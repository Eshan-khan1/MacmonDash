import AppKit
import SwiftTerm
import MacmonDashCore
import os.log

private let log = Logger(subsystem: "com.local.macmondash", category: "App")

/// Clear Dark’s 16 ANSI colors, so macmon’s green matches the overlays.
private let tuiAnsiColors: [Color] = [
  Color(red8: 53, green8: 66, blue8: 76),
  Color(red8: 180, green8: 86, blue8: 72),
  Color(red8: 108, green8: 170, blue8: 113),
  Color(red8: 196, green8: 172, blue8: 98),
  Color(red8: 109, green8: 150, blue8: 180),
  Color(red8: 189, green8: 123, blue8: 205),
  Color(red8: 124, green8: 203, blue8: 205),
  Color(red8: 222, green8: 229, blue8: 235),
  Color(red8: 70, green8: 92, blue8: 109),
  Color(red8: 223, green8: 108, blue8: 90),
  Color(red8: 121, green8: 190, blue8: 126),
  Color(red8: 229, green8: 200, blue8: 114),
  Color(red8: 103, green8: 181, blue8: 237),
  Color(red8: 211, green8: 137, blue8: 229),
  Color(red8: 132, green8: 221, blue8: 224),
  Color(red8: 229, green8: 239, blue8: 245),
]

/// Allows free horizontal/vertical resize (no cell snapping).
final class ResizableMacmonWindow: NSWindow {
  override var resizeIncrements: NSSize {
    get { NSSize(width: 1, height: 1) }
    set {}
  }

  override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
    var r = super.constrainFrameRect(frameRect, to: screen)
    // Never clamp width to a fixed value — only keep a small minimum.
    if r.width < 500 { r.size.width = 500 }
    if r.height < 320 { r.size.height = 320 }
    return r
  }
}

/// macmon TUI + small fan overlay in the CPU power box only.
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, LocalProcessTerminalViewDelegate {
  private var window: ResizableMacmonWindow?
  private var terminal: LocalProcessTerminalView?
  private var fanOverlay: CPUFanOverlayView?
  private let fanMenu = FanMenuBar()
  private var bottomChrome = BottomSectionChrome()
  private let graphStripes = GraphStripeOverlay(frame: .zero)
  private var metricsPipe = MetricsPipe()
  private let helperSetup = HelperSetup()
  private var pingTimer: Timer?
  private var sawFirstSample = false
  private var lastMetrics = LiveMetrics()
  private let ramButton = RamToggleButton(frame: .zero)
  private let ramAppsList = RamAppsListView(frame: .zero)
  private let helpLinePatch = GridTextPatch(frame: .zero)
  private var showingRamApps = false
  private var ramListRefreshing = false
  private let settingsButton = SettingsGearButton(frame: .zero)
  private var settingsPanel: SettingsPanelController?
  private let cpuLeftTitle = GridTextPatch(frame: .zero)
  private let cpuRightTitle = GridTextPatch(frame: .zero)
  private let cpuHeaderPatch = GridTextPatch(frame: .zero)
  private var clusterFix = ClusterCorrection.none
  /// User slider targets (0…1). When > 0.05, SMC manual mode is active.
  private var level0: Double = 0
  private var level1: Double = 0
  private var manual0 = false
  private var manual1 = false
  private var maxRpm0 = 4000
  private var maxRpm1 = 4000
  private var writeWork0: DispatchWorkItem?
  private var writeWork1: DispatchWorkItem?
  private var autoWriteWork: DispatchWorkItem?
  private let autoFan = AutoFanController()
  /// Last auto-commanded level (nil = system AUTO). Avoids redundant SMC writes.
  private var lastAutoLevel: Double?
  /// Delayed pipe realign so Temp/Power start with the TUI sampler.
  private var pipeRealignWork: DispatchWorkItem?
  private var started = false
  private var startAttempts = 0
  private var termCols = 0
  private var termRows = 0
  private var keyMonitor: Any?
  /// When false, Quit / ⌘Q parks to the menu bar instead of exiting.
  private var allowTerminate = false

  func applicationDidFinishLaunching(_ notification: Notification) {
    UserDefaults.standard.removeObject(forKey: "NSWindow Frame MacmonDashMain")
    AppMenu.install(target: self)

    let content = NSView(frame: NSRect(x: 0, y: 0, width: 920, height: 580))
    content.wantsLayer = true
    content.layer?.backgroundColor = tuiBackground.cgColor
    content.autoresizesSubviews = true

    let term = LocalProcessTerminalView(frame: content.bounds)
    term.autoresizingMask = [.width, .height]
    term.processDelegate = self
    term.nativeBackgroundColor = tuiBackground
    term.nativeForegroundColor = tuiText
    term.installColors(tuiAnsiColors)
    term.font = NSFont(name: "SF Mono", size: 12)
      ?? NSFont(name: "Menlo", size: 12)
      ?? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    content.addSubview(term)
    self.terminal = term
    graphStripes.frame = content.bounds
    graphStripes.autoresizingMask = [.width, .height]
    content.addSubview(graphStripes)

    // Frame-based overlay (no Auto Layout) so it cannot lock window width.
    let overlay = CPUFanOverlayView(frame: .zero)
    overlay.autoresizingMask = []
    overlay.onSlider0 = { [weak self] v in self?.userMovedSlider(index: 0, level: v) }
    overlay.onSlider1 = { [weak self] v in self?.userMovedSlider(index: 1, level: v) }
    self.fanOverlay = overlay
    fanMenu.install()
    fanMenu.onShowDashboard = { [weak self] in self?.showMainWindow(nil) }
    fanMenu.onQuit = { [weak self] in self?.quitFully(nil) }
    fanMenu.overlay.onSlider0 = { [weak self] v in self?.userMovedSlider(index: 0, level: v) }
    fanMenu.overlay.onSlider1 = { [weak self] v in self?.userMovedSlider(index: 1, level: v) }
    // RAM list sits above the TUI/stripes but under Temp/Power/Fans so it cannot
    // paint over the bottom band if the box height is a cell off.
    content.addSubview(ramAppsList, positioned: .above, relativeTo: graphStripes)

    // Temp (middle) + Power (right) over macmon; fans in the CPU cell on top.
    bottomChrome.install(on: content)
    content.addSubview(overlay, positioned: .above, relativeTo: bottomChrome.powerPanel)

    // RAM box: SHOW/HIDE top memory apps (also 'm' / Esc).
    ramButton.onClick = { [weak self] in self?.toggleRamApps() }
    settingsButton.onClick = { [weak self] in self?.showSettings(nil) }
    content.addSubview(ramButton)
    content.addSubview(helpLinePatch)
    content.addSubview(settingsButton)
    content.addSubview(cpuLeftTitle)
    content.addSubview(cpuRightTitle)
    content.addSubview(cpuHeaderPatch)

    let window = ResizableMacmonWindow(
      contentRect: NSRect(x: 0, y: 0, width: 920, height: 580),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: false
    )
    window.title = "MacmonDash"
    window.contentView = content
    window.backgroundColor = tuiBackground
    // Force free pixel resize (terminals often snap to cell size).
    window.resizeIncrements = NSSize(width: 1, height: 1)
    window.aspectRatio = .zero
    window.contentAspectRatio = .zero
    window.minSize = NSSize(width: 500, height: 320)
    window.maxSize = NSSize(width: 50_000, height: 50_000)
    window.contentMinSize = NSSize(width: 500, height: 320)
    window.contentMaxSize = NSSize(width: 50_000, height: 50_000)
    window.isReleasedWhenClosed = false
    window.styleMask.insert(.resizable)
    window.center()
    window.makeKeyAndOrderFront(nil)
    self.window = window

    NotificationCenter.default.addObserver(
      self,
      selector: #selector(relayoutOverlay),
      name: NSWindow.didResizeNotification,
      object: window
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(windowDidEndLiveResize),
      name: NSWindow.didEndLiveResizeNotification,
      object: window
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(mainWindowWillClose),
      name: NSWindow.willCloseNotification,
      object: window
    )

    NSApp.activate(ignoringOtherApps: true)
    // Match overlays to macmon’s saved color/interval before the TUI starts
    // (macmon persists `~/.config/macmon.json`; we used to always start on Green).
    applyMacmonConfigSync(restartPipe: false)
    installMacmonKeySync()
    scheduleStart()
    startMetricsPipe()
    DispatchQueue.main.async { [weak self] in self?.relayoutOverlay() }

    AppSettings.migrateFanModeToAutoIfNeeded()
    AppSettings.migrateWiderFanCurveIfNeeded()
    autoFan.onHardLimit = { tempF in ThermalAlerts.hardLimitReached(tempF: tempF) }
    autoFan.onRisingAtMax = { tempF in ThermalAlerts.risingAtMax(tempF: tempF) }
    autoFan.onSensorLost = { [weak self] in
      guard let self, AppSettings.fanControlMode == .auto else { return }
      self.releaseAutoFans(reason: "sensor-lost")
    }
    ThermalAlerts.requestAuthorizationIfNeeded()
    applyFanModeCadence()

    // While any fan is held manual (user or auto curve), keep the helper watchdog fed.
    pingTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
      Task { @MainActor in
        guard let self else { return }
        let autoHold = AppSettings.fanControlMode == .auto && self.autoFan.holdingManual
        guard self.manual0 || self.manual1 || autoHold else { return }
        FanPrivileged.ping()
      }
    }

    // First launch: explain the app + offer the privileged helper (after the
    // window is up so the dialog has something to sit on).
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
      guard let self else { return }
      self.helperSetup.showWelcomeIfNeeded(window: self.window)
    }
    // Optional GitHub Releases check (one GET). Silent unless a newer tag exists.
    UpdateChecker.checkOnLaunch(window: window)

    ClusterLabels.load { [weak self] fix in
      guard let self else { return }
      self.clusterFix = fix
      self.relayoutOverlay()
    }
  }

  // MARK: - Menu actions

  @objc func checkForUpdates(_ sender: Any?) {
    UpdateChecker.check(manual: true, window: window)
  }

  @objc func showSettings(_ sender: Any?) {
    // Fresh panel each time so fields reflect current AppSettings.
    settingsPanel = SettingsPanelController { [weak self] in
      self?.settingsDidApply()
    }
    settingsPanel?.show(relativeTo: window)
  }

  private func settingsDidApply() {
    applyFanModeCadence()
    if AppSettings.fanControlMode == .auto {
      autoFan.reset()
      lastAutoLevel = nil
      // Clear user-manual flags so auto owns the sliders.
      manual0 = false
      manual1 = false
    } else {
      releaseAutoFans(reason: "settings-manual")
    }
    bottomChrome.update(lastMetrics)
    fanMenu.update(
      fans: lastMetrics.fans,
      manual0: sliderDisplay0(),
      manual1: sliderDisplay1(),
      tempC: lastMetrics.displayTemp,
      mode: AppSettings.fanControlMode
    )
    if window?.isVisible == true {
      fanOverlay?.update(
        fans: lastMetrics.fans,
        manual0: sliderDisplay0(),
        manual1: sliderDisplay1(),
        tempC: lastMetrics.displayTemp
      )
    }
    settingsButton.needsDisplay = true
  }

  /// Pipe interval: 1s while Auto is on (even parked); else dashboard/background cadence.
  private func applyFanModeCadence() {
    if AppSettings.fanControlMode == .auto {
      metricsPipe.setIntervalMs(MetricsCadence.foregroundMs)
    } else if window?.isVisible == true {
      metricsPipe.setIntervalMs(MetricsCadence.dashboardMs)
    } else {
      metricsPipe.setIntervalMs(MetricsCadence.backgroundMs)
    }
  }

  private func sliderDisplay0() -> Double? {
    if AppSettings.fanControlMode == .auto {
      if case .manual(let level) = autoFan.lastCommand { return level }
      return nil
    }
    return manual0 ? level0 : nil
  }

  private func sliderDisplay1() -> Double? {
    if AppSettings.fanControlMode == .auto {
      if case .manual(let level) = autoFan.lastCommand { return level }
      return nil
    }
    return manual1 ? level1 : nil
  }

  private func trackContext() -> HardwareTrackContext {
    let cmd: FanCommand = {
      if AppSettings.fanControlMode == .auto {
        return autoFan.lastCommand
      }
      // Manual: if either slider is up, record the max commanded level.
      let l0 = manual0 ? level0 : 0
      let l1 = manual1 ? level1 : 0
      let peak = max(l0, l1)
      return peak > 0.05 ? .manual(level: peak) : .systemAuto
    }()
    return HardwareTrackContext(
      mode: AppSettings.fanControlMode,
      command: cmd,
      smoothedTempF: autoFan.lastSmoothedF,
      targetLevel0: sliderDisplay0(),
      targetLevel1: sliderDisplay1()
    )
  }

  @objc func showAbout(_ sender: Any?) {
    let credits = NSMutableAttributedString(string: """
      Live Apple Silicon monitor built on macmon by vladkens (TUI) \
      and SwiftTerm by Miguel de Icaza.

      Fan control via a LaunchDaemon helper (SMC).
      """)
    credits.addAttributes(
      [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor],
      range: NSRange(location: 0, length: credits.length)
    )
    NSApp.orderFrontStandardAboutPanel(options: [
      .credits: credits,
      .applicationName: "MacmonDash",
    ])
    NSApp.activate(ignoringOtherApps: true)
  }

  @objc func installHelper(_ sender: Any?) {
    helperSetup.ensureReady(reason: .menu, window: window) { _ in }
  }

  @objc func removeHelper(_ sender: Any?) {
    // Hand fans back before the daemon disappears.
    allFansAuto(nil)
    helperSetup.removeHelper(window: window) { ok in
      log.info("remove helper ok=\(ok)")
    }
  }

  @objc func helperStatus(_ sender: Any?) {
    helperSetup.showHelperStatus(window: window)
  }

  @objc func allFansAuto(_ sender: Any?) {
    let wasManual = manual0 || manual1
    level0 = 0; level1 = 0
    manual0 = false; manual1 = false
    fanOverlay?.slider0.value = 0
    fanOverlay?.slider1.value = 0
    fanMenu.overlay.slider0.value = 0
    fanMenu.overlay.slider1.value = 0
    guard wasManual else { return }
    DispatchQueue.global(qos: .userInitiated).async {
      FanPrivileged.setAutoSilently(fanIndex: 0)
      FanPrivileged.setAutoSilently(fanIndex: 1)
    }
  }

  @objc func openRepo(_ sender: Any?) {
    NSWorkspace.shared.open(AppMenu.repoURL)
  }

  @objc func openIssues(_ sender: Any?) {
    NSWorkspace.shared.open(AppMenu.repoURL.appendingPathComponent("issues"))
  }

  /// Keep the helper items honest: Install / Update / Remove per current state.
  func menuNeedsUpdate(_ menu: NSMenu) {
    let installed = FanPrivileged.filesInstalled
    if let item = menu.item(withTag: AppMenu.MenuTag.installHelper.rawValue) {
      item.title = installed ? "Update Fan Helper…" : "Install Fan Helper…"
      item.isHidden = installed && helperSetup.isReady
    }
    if let item = menu.item(withTag: AppMenu.MenuTag.removeHelper.rawValue) {
      item.isHidden = !installed
    }
  }

  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    if item.action == #selector(allFansAuto(_:)) { return fanOverlay?.hasFans ?? false }
    return true
  }

  @objc private func windowDidEndLiveResize() {
    relayoutOverlay()
  }

  /// Closing the window parks the dashboard; metrics + menu-bar fans keep running.
  @objc private func mainWindowWillClose(_ note: Notification) {
    pipeRealignWork?.cancel()
    pipeRealignWork = nil
    if started {
      terminal?.terminate()
      started = false
    }
    fanOverlay?.animationsEnabled = false
    // Auto mode stays at 1s in the background; otherwise light pulse for the menu bar.
    applyFanModeCadence()
    // Drop the Dock icon; the ° status item stays in the menu bar.
    NSApp.setActivationPolicy(.accessory)
  }

  /// App menu Quit / ⌘Q — leave the menu-bar temp control running.
  @objc func parkToMenuBar(_ sender: Any?) {
    guard let window else {
      NSApp.setActivationPolicy(.accessory)
      return
    }
    if window.isVisible {
      window.close()
    } else {
      NSApp.setActivationPolicy(.accessory)
    }
  }

  /// Status-item menu Quit — actually exit the process.
  @objc func quitFully(_ sender: Any?) {
    allowTerminate = true
    NSApp.terminate(nil)
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if allowTerminate { return .terminateNow }
    parkToMenuBar(nil)
    return .terminateCancel
  }

  @objc func showMainWindow(_ sender: Any?) {
    guard let window else { return }
    NSApp.setActivationPolicy(.regular)
    applyFanModeCadence()
    fanOverlay?.animationsEnabled = true
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    if !started {
      startAttempts = 0
      scheduleStart()
    }
    relayoutOverlay()
  }

  /// Fans in the CPU cell + Temp/Power panels on the terminal grid.
  @objc private func relayoutOverlay() {
    guard let root = window?.contentView, let overlay = fanOverlay, let term = terminal else { return }
    let scale = window?.backingScaleFactor ?? 2
    let font = term.font
    let grid = TerminalGrid(
      cols: termCols, rows: termRows, font: font,
      viewHeight: term.bounds.height, scale: scale
    )
    let cpuInner = bottomChrome.relayout(grid: grid)
    overlay.isHidden = false
    if let cell = cpuInner {
      overlay.frame = cell.insetBy(dx: 2, dy: 2)
    } else {
      overlay.frame = .zero
    }
    overlay.needsLayout = true
    overlay.layoutSubtreeIfNeeded()

    if let g = grid {
      let top = TuiTopLayout(cols: g.cols, rows: g.rows)
      // Hide RAM graph stripes while the app list covers that cell.
      var stripeCells = [top.cpuLeft, top.cpuRight, top.gpu]
      if !showingRamApps { stripeCells.insert(top.ram, at: 2) }
      graphStripes.place(grid: g, cells: stripeCells)
      // Text button on the RAM box title row, just left of the right-aligned
      // " SWAP x.xx / y.y GB " title (20 cells, ends 1 cell before the corner).
      let ram = top.ram
      let swapStart = ram.col + ram.w - 1 - 20
      let bw = ramButton.widthInCells
      let bcol = swapStart - 1 - bw
      ramButton.font = g.font
      ramButton.baselineOffset = g.baselineOffset
      ramButton.cellW = g.cellW
      ramButton.frame = g.rect(col: bcol, row: ram.row, w: bw, h: 1)

      let inner = ram.inner
      // Cover the full RAM inner so macmon’s graph cannot peek through.
      // Do not snap the frame height — leftover pixels would show the green graph.
      let listH = max(inner.h, 0)
      let listW = max(inner.w, 0)
      if showingRamApps, listW > 0, listH > 0 {
        ramAppsList.font = g.font
        ramAppsList.baselineOffset = g.baselineOffset
        ramAppsList.cellH = g.cellH
        ramAppsList.cellW = g.cellW
        var box = g.rect(col: inner.col, row: inner.row, w: listW, h: listH)
        // Stay inside the box border / GPU split glyphs.
        box = box.insetBy(dx: 1, dy: 1)
        // Keep two terminal rows clear above the bottom Fans/Temp/Power band so
        // text cannot sit on the shared border (layout can be a cell taller than
        // macmon’s painted RAM box).
        let ramBorderTop = g.rect(col: ram.col, row: ram.row + ram.h - 1, w: 1, h: 1).maxY
        var floorY = ramBorderTop
        if let bottom = bottomChrome.layout {
          let clearRow = max(bottom.outer.row - 2, 0)
          let clearTop = g.rect(col: 0, row: clearRow, w: 1, h: 1).maxY
          floorY = max(floorY, clearTop)
        }
        if box.minY < floorY {
          let topY = box.maxY
          box.origin.y = floorY
          box.size.height = max(topY - floorY, 0)
        }
        ramAppsList.frame = box
        ramAppsList.isHidden = false
      } else {
        ramAppsList.frame = .zero
        ramAppsList.isHidden = true
      }

      // macmon 0.7.2 mislabels clusters on macOS 27. Titles sit on the box
      // border: one leading space, then "X-CPU".
      placePatch(
        cpuLeftTitle, text: clusterFix.leftTitle, width: ClusterCorrection.boxTitleWidth,
        col: top.cpuLeft.col + 2, row: top.cpuLeft.row, grid: g
      )
      placePatch(
        cpuRightTitle, text: clusterFix.rightTitle, width: ClusterCorrection.boxTitleWidth,
        col: top.cpuRight.col + 2, row: top.cpuRight.row, grid: g
      )
      placePatch(
        cpuHeaderPatch, text: clusterFix.headerText, width: clusterFix.headerWidth,
        col: clusterFix.headerCol, row: top.outer.row, grid: g
      )

      // Cover macmon’s help footer and add 'm' - memory.
      let help = helpLineText()
      placePatch(
        helpLinePatch, text: help, width: help.count,
        col: max(g.cols - 1 - help.count, 0), row: g.rows - 1, grid: g
      )

      // Cover macmon’s right-aligned “macmon v0.7.2” with a Settings gear.
      let sw = SettingsGearButton.widthInCells
      let scol = top.outer.col + top.outer.w - 1 - sw
      settingsButton.font = g.font
      settingsButton.baselineOffset = g.baselineOffset
      settingsButton.frame = g.rect(col: scol, row: top.outer.row, w: sw, h: 1)
    } else {
      graphStripes.place(grid: nil, cells: [])
      ramButton.frame = .zero
      ramAppsList.frame = .zero
      ramAppsList.isHidden = true
      helpLinePatch.frame = .zero
      settingsButton.frame = .zero
      cpuLeftTitle.frame = .zero
      cpuRightTitle.frame = .zero
      cpuHeaderPatch.frame = .zero
    }
    _ = root
  }

  private func placePatch(_ patch: GridTextPatch, text: String?, width: Int, col: Int, row: Int, grid g: TerminalGrid) {
    guard let text, width > 0 else {
      patch.frame = .zero
      return
    }
    patch.font = g.font
    patch.baselineOffset = g.baselineOffset
    patch.text = text
    patch.frame = g.rect(col: col, row: row, w: width, h: 1)
  }

  private func helpLineText() -> String {
    "'q' - quit, 'c' - color, 'v' - view, 'm' - memory | -/+ \(MetricsCadence.dashboardMs)ms"
  }

  private func toggleRamApps() {
    setRamAppsVisible(!showingRamApps)
  }

  private func setRamAppsVisible(_ on: Bool) {
    showingRamApps = on
    ramButton.label = on ? "HIDE" : "SHOW"
    ramButton.toolTip = on ? "Hide memory app list (m / Esc)" : "Show top memory apps (m)"
    if on {
      refreshRamAppsList()
    } else {
      ramAppsList.entries = []
    }
    relayoutOverlay()
  }

  private func refreshRamAppsList() {
    guard showingRamApps, !ramListRefreshing else { return }
    ramListRefreshing = true
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let entries = RamMemory.topApps(limit: 15)
      DispatchQueue.main.async {
        guard let self else { return }
        self.ramListRefreshing = false
        guard self.showingRamApps else { return }
        self.ramAppsList.entries = entries
      }
    }
  }

  private func startMetricsPipe() {
    guard let path = resourcePath("macmon10") else { return }
    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    // Each callback is one full tick: fans + power + package/battery temps together.
    metricsPipe.onUpdate = { [weak self] m in
      guard let self else { return }
      let dashboardUp = self.window?.isVisible == true
      // Sparklines must advance every tick (even when flat) or they drift vs macmon.
      if dashboardUp {
        self.bottomChrome.update(m)
        if self.showingRamApps {
          self.refreshRamAppsList()
        }
      }
      var autoChanged = false
      // Auto curve, or hard-limit safety even if the user left Manual on.
      let tempF = m.displayTemp > 1 ? m.displayTemp * 9 / 5 + 32 : 0
      let forceSafety = tempF >= AppSettings.hardLimitF
      if AppSettings.fanControlMode == .auto || forceSafety {
        if forceSafety, AppSettings.fanControlMode != .auto {
          // Emergency: engage Auto so the curve owns the fans at hard limit.
          AppSettings.fanControlMode = .auto
          self.applyFanModeCadence()
        }
        let before = self.lastAutoLevel
        self.applyAutoFan(m)
        autoChanged = before != self.lastAutoLevel
      }
      // LLM training dataset (JSONL) + CSV — after control so labels match this tick.
      MetricsLogger.append(m, context: self.trackContext())
      let fans = m.fans
      if !self.sawFirstSample {
        self.sawFirstSample = true
        // Fanless Macs (MacBook Air): hide sliders, say so.
        let present = !fans.isEmpty
        self.fanOverlay?.hasFans = present
        self.fanMenu.overlay.hasFans = present
      }
      if fans.count > 0, fans[0].maxRpm > 0 { self.maxRpm0 = fans[0].maxRpm }
      if fans.count > 1, fans[1].maxRpm > 0 {
        self.maxRpm1 = fans[1].maxRpm
      } else if fans.count == 1, fans[0].maxRpm > 0 {
        self.maxRpm1 = fans[0].maxRpm
      }
      // Fans / menu bar can skip identical samples unless auto command changed.
      let metricsChanged = m != self.lastMetrics
      self.lastMetrics = m
      guard metricsChanged || autoChanged else { return }
      let d0 = self.sliderDisplay0()
      let d1 = self.sliderDisplay1()
      let tempC = m.displayTemp
      if dashboardUp {
        self.fanOverlay?.update(fans: fans, manual0: d0, manual1: d1, tempC: tempC)
      }
      self.fanMenu.update(
        fans: fans, manual0: d0, manual1: d1, tempC: tempC,
        mode: AppSettings.fanControlMode
      )
    }
    let startMs = AppSettings.fanControlMode == .auto
      ? MetricsCadence.foregroundMs
      : MetricsCadence.dashboardMs
    metricsPipe.start(macmon10Path: path, intervalMs: startMs)
  }

  private func applyAutoFan(_ m: LiveMetrics) {
    guard fanOverlay?.hasFans != false else { return }
    let cmd = autoFan.evaluate(m)
    switch cmd {
    case .systemAuto:
      if lastAutoLevel != nil {
        lastAutoLevel = nil
        scheduleAutoFanWrite(level: nil)
      }
    case .manual(let level):
      let clamped = min(max(level, 0), 1)
      // 1% steps so the target visibly follows temperature (was 2%).
      if lastAutoLevel == nil || abs((lastAutoLevel ?? -1) - clamped) > 0.01 {
        lastAutoLevel = clamped
        scheduleAutoFanWrite(level: clamped)
      }
      level0 = clamped
      level1 = clamped
    }
  }

  private func scheduleAutoFanWrite(level: Double?) {
    autoWriteWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      guard AppSettings.fanControlMode == .auto else { return }
      if let level, level > 0.05, !self.helperSetup.isReady {
        self.helperSetup.ensureReady(reason: .fans, window: self.window) { [weak self] outcome in
          guard let self, outcome == .ready else {
            // Declined helper — fall back to manual mode.
            AppSettings.fanControlMode = .manual
            return
          }
          self.performAutoFanWrite(level: level)
        }
        return
      }
      self.performAutoFanWrite(level: level)
    }
    autoWriteWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
  }

  private func performAutoFanWrite(level: Double?) {
    let max0 = Double(max(maxRpm0, 1))
    let max1 = Double(max(maxRpm1, 1))
    DispatchQueue.global(qos: .userInitiated).async {
      if let level, level > 0.05 {
        let rpm0 = max(max0 * 0.25, min(max0, level * max0))
        let rpm1 = max(max1 * 0.25, min(max1, level * max1))
        _ = FanPrivileged.setSpeed(fanIndex: 0, rpm: rpm0)
        _ = FanPrivileged.setSpeed(fanIndex: 1, rpm: rpm1)
        log.info("auto fans \(Int(level * 100))% → \(Int(rpm0))/\(Int(rpm1)) rpm")
      } else {
        _ = FanPrivileged.setAuto(fanIndex: 0)
        _ = FanPrivileged.setAuto(fanIndex: 1)
        log.info("auto fans → system AUTO")
      }
    }
  }

  private func releaseAutoFans(reason: String) {
    autoWriteWork?.cancel()
    lastAutoLevel = nil
    autoFan.reset()
    log.info("release auto fans (\(reason))")
    DispatchQueue.global(qos: .userInitiated).async {
      FanPrivileged.setAutoSilently(fanIndex: 0)
      FanPrivileged.setAutoSilently(fanIndex: 1)
    }
  }

  /// After macmon handles `c` / `-` / `+`, re-read its config so overlays stay aligned.
  private func installMacmonKeySync() {
    keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self else { return event }
      guard self.window?.isKeyWindow == true, self.window?.isVisible == true else { return event }
      let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
      // Ctrl+C quits macmon; ⌘ shortcuts belong to the menu.
      if mods.contains(.control) || mods.contains(.command) || mods.contains(.option) {
        return event
      }
      // Esc closes the RAM app list.
      if event.keyCode == 53 {
        if self.showingRamApps {
          self.setRamAppsVisible(false)
          return nil
        }
        return event
      }
      guard let ch = event.charactersIgnoringModifiers, ch.count == 1 else { return event }
      switch ch {
      case "m", "M":
        self.toggleRamApps()
        return nil
      case "c", "C", "-", "+", "=":
        // macmon saves ~/.config/macmon.json after handling the key — sync after it writes.
        let bumpPipe = (ch == "-" || ch == "+" || ch == "=")
        for delay in [0.05, 0.15, 0.35] as [Double] {
          DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.applyMacmonConfigSync(restartPipe: bumpPipe)
          }
        }
      default:
        break
      }
      return event
    }
  }

  private func applyMacmonConfigSync(restartPipe: Bool) {
    let (colorChanged, interval) = OverlayTheme.syncFromMacmonConfig()
    if let interval {
      let prev = MetricsCadence.dashboardMs
      MetricsCadence.dashboardMs = interval
      let changed = interval != prev || MetricsCadence.intervalMs != interval
      if changed, window?.isVisible == true || restartPipe {
        bottomChrome.resetHistory()
        metricsPipe.setIntervalMs(interval)
      }
    }
    if colorChanged { refreshOverlayTheme() }
    // Interval text in the help overlay tracks macmon’s -/+ changes.
    relayoutOverlay()
  }

  private func refreshOverlayTheme() {
    bottomChrome.applyTheme()
    fanOverlay?.applyTheme()
    fanMenu.overlay.applyTheme()
    ramButton.needsDisplay = true
    ramAppsList.needsDisplay = true
    helpLinePatch.needsDisplay = true
    settingsButton.needsDisplay = true
    cpuLeftTitle.needsDisplay = true
    cpuRightTitle.needsDisplay = true
    cpuHeaderPatch.needsDisplay = true
  }

  /// Either surface (window or menu bar) moved a fan slider.
  private func userMovedSlider(index: Int, level: Double) {
    // Dragging a slider exits Auto → Manual for both fans.
    if AppSettings.fanControlMode == .auto {
      AppSettings.fanControlMode = .manual
      autoWriteWork?.cancel()
      lastAutoLevel = nil
      autoFan.reset()
      applyFanModeCadence()
    }
    if index == 0 {
      level0 = level
      manual0 = level > 0.05
      fanOverlay?.slider0.applyExternal(level)
      fanMenu.overlay.slider0.applyExternal(level)
    } else {
      level1 = level
      manual1 = level > 0.05
      fanOverlay?.slider1.applyExternal(level)
      fanMenu.overlay.slider1.applyExternal(level)
    }
    scheduleFanWrite(index: index, level: level)
  }

  /// Debounced SMC write via the root fan helper. The first manual move asks
  /// the user to allow (install) the helper; declining snaps the slider back.
  private func scheduleFanWrite(index: Int, level: Double) {
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      if level > 0.05, !self.helperSetup.isReady {
        self.helperSetup.ensureReady(reason: .fans, window: self.window) { [weak self] outcome in
          guard let self else { return }
          if outcome == .ready { self.performFanWrite(index: index, level: level) }
          else { self.revertSlider(index: index) }
        }
        return
      }
      self.performFanWrite(index: index, level: level)
    }
    if index == 0 {
      writeWork0?.cancel()
      writeWork0 = work
    } else {
      writeWork1?.cancel()
      writeWork1 = work
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
  }

  /// Main thread in, blocking socket work on a background queue.
  private func performFanWrite(index: Int, level: Double) {
    let maxR = Double(max(index == 0 ? maxRpm0 : maxRpm1, 1))
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      if level <= 0.05 {
        let ok = FanPrivileged.setAuto(fanIndex: index)
        log.info("fan\(index) auto ok=\(ok)")
        return
      }
      // Floor ~25% so Apple Silicon fans actually leave 0 RPM.
      let rpm = max(maxR * 0.25, min(maxR, level * maxR))
      let ok = FanPrivileged.setSpeed(fanIndex: index, rpm: rpm)
      log.info("fan\(index) set \(Int(rpm)) rpm ok=\(ok)")
      guard !ok else { return }
      // Helper vanished (removed / stopped)? Re-check and give the slider back.
      DispatchQueue.main.async {
        guard let self else { return }
        self.helperSetup.refreshState()
        self.revertSlider(index: index)
      }
    }
  }

  private func revertSlider(index: Int) {
    if index == 0 {
      level0 = 0; manual0 = false
      fanOverlay?.slider0.value = 0
      fanMenu.overlay.slider0.value = 0
    } else {
      level1 = 0; manual1 = false
      fanOverlay?.slider1.value = 0
      fanMenu.overlay.slider1.value = 0
    }
  }

  private func scheduleStart() {
    startAttempts += 1
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
      guard let self, let term = self.terminal else { return }
      if term.bounds.width < 80 || term.bounds.height < 40 {
        if self.startAttempts < 30 { self.scheduleStart() }
        return
      }
      self.startMacmon()
      self.relayoutOverlay()
    }
  }

  private func resourcePath(_ name: String) -> String? {
    let fm = FileManager.default
    let candidates: [URL?] = [
      Bundle.main.resourceURL?.appendingPathComponent(name),
      Bundle.module.url(forResource: name, withExtension: nil),
      Bundle.main.resourceURL?
        .appendingPathComponent("MacmonDash_MacmonDash.bundle")
        .appendingPathComponent(name),
    ]
    for case let url? in candidates where fm.fileExists(atPath: url.path) {
      return url.path
    }
    return nil
  }

  private func startMacmon() {
    guard let term = terminal, !started else { return }
    guard let path = resourcePath("macmon") else {
      term.feed(text: "\r\nmacmon binary missing\r\n")
      return
    }
    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)

    var env = Terminal.getEnvironmentVariables(termName: "xterm-256color")
    env.removeAll { $0.hasPrefix("PATH=") || $0.hasPrefix("HOME=") }
    env.append("PATH=/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin")
    env.append("HOME=\(FileManager.default.homeDirectoryForCurrentUser.path)")
    env.append("TERM_PROGRAM=Apple_Terminal")
    env.append("COLORTERM=truecolor")

    started = true
    term.startProcess(
      executable: path,
      args: ["-i", "\(MetricsCadence.dashboardMs)"],
      environment: env,
      execName: "macmon"
    )
    // Let macmon finish spawn/init, then restart the pipe so both samplers
    // open their first interval window together.
    pipeRealignWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.started, self.window?.isVisible == true else { return }
      self.bottomChrome.resetHistory()
      self.metricsPipe.realign(intervalMs: MetricsCadence.dashboardMs)
    }
    pipeRealignWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
  }

  /// Keep the process alive for the menu-bar fan / temp when the dashboard closes.
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag { showMainWindow(nil) }
    return true
  }

  func applicationWillTerminate(_ notification: Notification) {
    if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    keyMonitor = nil
    pipeRealignWork?.cancel()
    pipeRealignWork = nil
    autoWriteWork?.cancel()
    pingTimer?.invalidate()
    // Always hand fans back to macOS on exit (manual or auto curve).
    FanPrivileged.setAutoSilently(fanIndex: 0)
    FanPrivileged.setAutoSilently(fanIndex: 1)
    terminal?.terminate()
    metricsPipe.stop()
  }

  func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {
    // Never snap/resize the NSWindow to terminal cell size — that locked width.
    termCols = newCols
    termRows = newRows
    relayoutOverlay()
  }

  func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
    window?.title = title.isEmpty ? "MacmonDash" : title
  }

  func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

  func processTerminated(source: TerminalView, exitCode: Int32?) {
    pipeRealignWork?.cancel()
    pipeRealignWork = nil
    started = false
    // 'q' in the TUI: hide the dashboard; menu-bar fans stay. Abnormal exit: show message.
    if exitCode == 0 || exitCode == nil {
      if window?.isVisible == true { window?.close() }
    } else if window?.isVisible == true {
      terminal?.feed(text: "\r\n\r\n[macmon exited (\(exitCode!))]\r\n")
    }
  }

  func processFailedToStart(source: TerminalView, error: LocalProcessError) {
    pipeRealignWork?.cancel()
    pipeRealignWork = nil
    started = false
    terminal?.feed(text: "\r\nFailed to start macmon: \(error)\r\n")
  }
}
