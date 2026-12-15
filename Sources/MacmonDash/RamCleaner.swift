import AppKit
import Darwin

/// Amber accent for the RAM title-row toggle (reads as a button, not TUI text).
let buttonAmber = NSColor(srgbRed: 225 / 255, green: 190 / 255, blue: 30 / 255, alpha: 1)

/// Process + memory ranking for the RAM panel SHOW list.
enum RamMemory {
  struct ProcInfo {
    var pid: pid_t
    var ppid: pid_t
    var uid: uid_t
    var path: String
    var name: String { (path as NSString).lastPathComponent }
  }

  struct AppEntry {
    var name: String
    var bytes: UInt64
    var percent: Double
  }

  /// All processes via sysctl, with full executable paths.
  static func allProcesses() -> [ProcInfo] {
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
    var size = 0
    guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return [] }
    let count = size / MemoryLayout<kinfo_proc>.stride + 16
    var procs = [kinfo_proc](repeating: kinfo_proc(), count: count)
    size = count * MemoryLayout<kinfo_proc>.stride
    guard sysctl(&mib, 4, &procs, &size, nil, 0) == 0 else { return [] }
    let n = size / MemoryLayout<kinfo_proc>.stride
    var out: [ProcInfo] = []
    out.reserveCapacity(n)
    var buf = [CChar](repeating: 0, count: Int(4 * MAXPATHLEN))
    for i in 0..<n {
      let p = procs[i]
      let pid = p.kp_proc.p_pid
      guard pid > 0 else { continue }
      let len = proc_pidpath(pid, &buf, UInt32(buf.count))
      let path = len > 0 ? String(cString: buf) : ""
      out.append(ProcInfo(pid: pid, ppid: p.kp_eproc.e_ppid, uid: p.kp_eproc.e_ucred.cr_uid, path: path))
    }
    return out
  }

  /// Top apps by physical footprint, helpers rolled into their parent `.app`.
  static func topApps(limit: Int = 15) -> [AppEntry] {
    let total = max(ProcessInfo.processInfo.physicalMemory, 1)
    let me = ProcessInfo.processInfo.processIdentifier
    let apps = NSWorkspace.shared.runningApplications
    var bundles: [(path: String, name: String)] = []
    bundles.reserveCapacity(apps.count)
    for app in apps {
      guard let url = app.bundleURL else { continue }
      let name = app.localizedName
        ?? (url.deletingPathExtension().lastPathComponent)
      // Skip Helper/XPC app registrations so they roll into the parent .app.
      if name.localizedCaseInsensitiveContains("Helper") { continue }
      if url.path.localizedCaseInsensitiveContains("/Helpers/") { continue }
      bundles.append((url.path, name))
    }
    // Longest path first so nested helpers match the tightest parent.
    bundles.sort { $0.path.count > $1.path.count }

    struct Row {
      var pid: pid_t
      var ppid: pid_t
      var name: String
      var bytes: UInt64
    }
    var rows: [Row] = []
    rows.reserveCapacity(256)
    for p in allProcesses() {
      guard p.pid != me else { continue }
      let bytes = memoryBytes(pid: p.pid)
      guard bytes > 0 else { continue }
      let name = groupName(path: p.path, basename: p.name, bundles: bundles)
      rows.append(Row(pid: p.pid, ppid: p.ppid, name: name, bytes: bytes))
    }

    // Fold WebKit/XPC-style names into their parent app when we know it.
    var nameByPid: [pid_t: String] = [:]
    var ppidByPid: [pid_t: pid_t] = [:]
    for r in rows {
      nameByPid[r.pid] = r.name
      ppidByPid[r.pid] = r.ppid
    }
    for i in rows.indices where shouldFoldIntoParent(rows[i].name) {
      var pid = rows[i].ppid
      for _ in 0..<8 {
        guard let parentName = nameByPid[pid] else { break }
        if !shouldFoldIntoParent(parentName) {
          rows[i].name = parentName
          break
        }
        guard let next = ppidByPid[pid], next > 0, next != pid else { break }
        pid = next
      }
    }

    var byName: [String: UInt64] = [:]
    for r in rows {
      byName[r.name, default: 0] += r.bytes
    }

    return byName
      .map { AppEntry(name: $0.key, bytes: $0.value, percent: Double($0.value) / Double(total) * 100) }
      .sorted { $0.bytes > $1.bytes }
      .prefix(limit)
      .map { $0 }
  }

  private static func shouldFoldIntoParent(_ name: String) -> Bool {
    if name.hasPrefix("com.apple.WebKit") { return true }
    if name.hasPrefix("com.apple.") && name.contains("XPC") { return true }
    return false
  }

  private static func memoryBytes(pid: pid_t) -> UInt64 {
    var info = rusage_info_v4()
    let rc = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
        proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
      }
    }
    if rc == 0, info.ri_phys_footprint > 0 {
      return info.ri_phys_footprint
    }
    var ti = proc_taskinfo()
    let sz = Int32(MemoryLayout<proc_taskinfo>.stride)
    guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &ti, sz) == sz else { return 0 }
    return ti.pti_resident_size
  }

  private static func groupName(
    path: String,
    basename: String,
    bundles: [(path: String, name: String)]
  ) -> String {
    if !path.isEmpty {
      for b in bundles where path.hasPrefix(b.path + "/") || path == b.path {
        return b.name
      }
      // Walk real ".app/" bundle segments (not the ".app" inside ".apple").
      var best: String?
      var search = path.startIndex
      while let r = path.range(of: ".app/", options: [], range: search..<path.endIndex) {
        let appEnd = path.index(r.upperBound, offsetBy: -1) // points at trailing '/'
        let appPath = String(path[path.startIndex..<appEnd])
        let leaf = ((appPath as NSString).lastPathComponent as NSString).deletingPathExtension
        if !leaf.localizedCaseInsensitiveContains("Helper") {
          best = leaf
        } else if best == nil {
          best = stripHelperSuffix(leaf)
        }
        search = r.upperBound
      }
      if let best { return best }
    }
    return stripHelperSuffix(basename.isEmpty ? "Unknown" : basename)
  }

  private static func stripHelperSuffix(_ name: String) -> String {
    // "Foo Helper (Renderer)", "Foo Helper: shared-process", "Foo Helper"
    let markers = [" Helper (", " Helper(", " Helper:", " Helper"]
    for m in markers {
      if let r = name.range(of: m, options: .caseInsensitive) {
        let base = String(name[..<r.lowerBound])
        return base.isEmpty ? name : base
      }
    }
    return name
  }

  static func formatBytes(_ bytes: UInt64) -> String {
    let gb = Double(bytes) / 1_073_741_824
    if gb >= 1 {
      return String(format: "%.2f GB", gb)
    }
    let mb = Double(bytes) / 1_048_576
    if mb >= 10 {
      return String(format: "%.0f MB", mb)
    }
    return String(format: "%.1f MB", mb)
  }
}

/// Text button ("SHOW" / "HIDE") in a small rounded box on the RAM title row.
final class RamToggleButton: NSView {
  var onClick: (() -> Void)?
  var label = "SHOW" { didSet { needsDisplay = true } }
  var font: NSFont = .monospacedSystemFont(ofSize: 12, weight: .regular)
  var baselineOffset: CGFloat = 3
  var cellW: CGFloat = 7
  private var hovered = false { didSet { needsDisplay = true } }
  private var tracking: NSTrackingArea?

  /// Width in terminal cells: 1 pad + text + 1 pad.
  var widthInCells: Int { label.count + 2 }

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = false
    autoresizingMask = []
    toolTip = "Show top memory apps (m)"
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
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }
    tuiBackground.setFill()
    bounds.fill()

    let accent = buttonAmber
    let box = bounds.insetBy(dx: 0.5, dy: 0.5)
    let path = NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3)
    path.lineWidth = 1
    if hovered {
      accent.setFill()
      path.fill()
    } else {
      accent.setStroke()
      path.stroke()
    }

    let textColor: NSColor = hovered ? .black : accent
    let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: textColor]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: label, attributes: attrs))
    ctx.saveGState()
    ctx.textMatrix = .identity
    ctx.textPosition = CGPoint(x: bounds.minX + cellW, y: bounds.minY + baselineOffset)
    CTLineDraw(line, ctx)
    ctx.restoreGState()
  }
}

/// Covers the RAM graph cells with a top-apps memory list.
final class RamAppsListView: NSView {
  var entries: [RamMemory.AppEntry] = [] {
    didSet { needsDisplay = true }
  }
  var font: NSFont = .monospacedSystemFont(ofSize: 12, weight: .regular)
  var baselineOffset: CGFloat = 3
  var cellH: CGFloat = 16
  var cellW: CGFloat = 7

  override init(frame: NSRect) {
    super.init(frame: frame)
    // Layer-backed clipping is required — clipsToBounds alone does not clip
    // Core Text text on a non-layer NSView, which is what caused the leak.
    wantsLayer = true
    layer?.backgroundColor = tuiBackground.cgColor
    clipsToBounds = true
    autoresizingMask = []
    isHidden = true
  }

  required init?(coder: NSCoder) { fatalError() }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func draw(_ dirtyRect: NSRect) {
    layer?.backgroundColor = tuiBackground.cgColor
    tuiBackground.setFill()
    bounds.fill()
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }

    let h = max(cellH, 1)
    let w = max(cellW, 1)
    // Opaque fill covers the frame; leave two text-rows of bottom clearance so
    // the last name never sits on macmon’s bottom border line, and two cols on
    // the right so % never touches the GPU split.
    let rows = max(Int(floor(bounds.height / h)) - 2, 0)
    let cols = max(Int(floor(bounds.width / w)) - 2, 0)
    let count = min(entries.count, rows, 15)
    guard count > 0, cols > 10 else { return }

    // Columns: name | size(8) | pct(5) with single-space gaps.
    let sizeW = 8
    let pctW = 5
    let nameW = max(cols - sizeW - pctW - 2, 4)
    let originX = bounds.minX + w  // one-cell left inset from the box border

    let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: tuiGreen]
    let maxTextW = CGFloat(cols) * w

    ctx.saveGState()
    ctx.clip(to: bounds.insetBy(dx: 0, dy: 0))
    ctx.textMatrix = .identity
    for i in 0..<count {
      let e = entries[i]
      let name = fit(e.name, width: nameW)
      let size = fit(RamMemory.formatBytes(e.bytes), width: sizeW, right: true)
      let pct = fit(String(format: "%4.1f%%", e.percent), width: pctW, right: true)
      var lineText = "\(name) \(size) \(pct)"
      var line = CTLineCreateWithAttributedString(NSAttributedString(string: lineText, attributes: attrs))
      // Hard-cap pixel width so glyphs cannot paint into the GPU panel.
      var textW = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
      var shrink = nameW
      while textW > maxTextW, shrink > 4 {
        shrink -= 1
        lineText = "\(fit(e.name, width: shrink)) \(size) \(pct)"
        line = CTLineCreateWithAttributedString(NSAttributedString(string: lineText, attributes: attrs))
        textW = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
      }
      let y = bounds.maxY - CGFloat(i + 1) * h + baselineOffset
      guard y >= h * 0.25, y < bounds.maxY else { continue }
      ctx.textPosition = CGPoint(x: originX, y: y)
      CTLineDraw(line, ctx)
    }
    ctx.restoreGState()
  }

  private func fit(_ s: String, width: Int, right: Bool = false) -> String {
    if width <= 0 { return "" }
    if s.count == width { return s }
    if s.count < width {
      let pad = String(repeating: " ", count: width - s.count)
      return right ? pad + s : s + pad
    }
    if width == 1 { return String(s.prefix(1)) }
    // ASCII ellipsis — one cell wide in SF Mono / Menlo.
    return String(s.prefix(width - 1)) + "."
  }
}
