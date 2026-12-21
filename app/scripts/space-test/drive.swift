import AppKit
// Drives Space switches and full-screen reveals, recording at ~100 Hz:
// t, spaceID, spaceType, barDrawn, pointerY, wing(alpha/x per Wingbar panel)
let h = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
typealias ConnFn = @convention(c) () -> Int32
typealias CopyFn = @convention(c) (Int32) -> Unmanaged<CFArray>
let cid = unsafeBitCast(dlsym(h, "SLSMainConnectionID")!, to: ConnFn.self)()
let copySpaces = unsafeBitCast(dlsym(h, "SLSCopyManagedDisplaySpaces")!, to: CopyFn.self)
func currentSpace() -> (Int, Int) {
  for d in copySpaces(cid).takeRetainedValue() as? [[String: Any]] ?? [] {
    if let cur = d["Current Space"] as? [String: Any] { return ((cur["ManagedSpaceID"] as? Int) ?? -1, (cur["type"] as? Int) ?? -1) }
  }
  return (-1, -1)
}
let screen = NSScreen.screens[0].frame
let start = Date()
var rows: [String] = []
let lock = NSLock()
var running = true
func sample() {
  let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
  var bar = 0; var wing: [String] = []
  for w in list where (w[kCGWindowLayer as String] as? Int) == 25 {
    guard let b = w[kCGWindowBounds as String] as? [String: CGFloat], b["Y"] == 0 else { continue }
    let owner = w[kCGWindowOwnerName as String] as? String ?? ""
    if owner == "Wingbar" {
      let a = (w[kCGWindowAlpha as String] as? Double) ?? 0
      wing.append(String(format: "%d:%.2f:%d:%d", Int(b["Width"]!), a, Int(b["X"]!), (w[kCGWindowNumber as String] as? Int) ?? 0))
    } else if owner != "Dock", (b["Height"] ?? 0) < 60, (b["Width"] ?? 0) <= 400 { bar = 1 }
    // (The Dock's windows here are copies of Wingbar's own panels, not the bar.)
  }
  let (sid, stype) = currentSpace()
  let py = Int(screen.maxY - NSEvent.mouseLocation.y)
  let row = String(format: "%.3f", Date().timeIntervalSince(start)) + ",\(sid),\(stype),\(bar),\(py),\(wing.joined(separator: " "))"
  lock.lock(); rows.append(row); lock.unlock()
}
Thread.detachNewThread { while running { sample(); usleep(8000) } }

func key(_ code: CGKeyCode) {
  let src = CGEventSource(stateID: .hidSystemState)
  let ctrlDown = CGEvent(keyboardEventSource: src, virtualKey: 59, keyDown: true)!; ctrlDown.flags = .maskControl
  ctrlDown.post(tap: .cghidEventTap); usleep(30000)
  for down in [true, false] {
    let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down)!
    e.flags = [.maskControl, .maskSecondaryFn, .maskNumericPad]
    e.post(tap: .cghidEventTap)
    usleep(30000)
  }
  let ctrlUp = CGEvent(keyboardEventSource: src, virtualKey: 59, keyDown: false)!; ctrlUp.flags = []
  ctrlUp.post(tap: .cghidEventTap)
}
/// A three-finger swipe `dir` (+1 = towards the Space on the right) that goes
/// part way and is cancelled, so the Dock bounces back. Private event fields.
func bounce(_ dir: Double) {
  func post(_ phase: Int64, _ progress: Double) {
    let e = CGEvent(source: nil)!
    let f = { (n: UInt32) in CGEventField(rawValue: n)! }
    e.setIntegerValueField(f(55), value: 30)   // dock control
    e.setIntegerValueField(f(110), value: 23)  // dock swipe
    e.setIntegerValueField(f(132), value: phase)
    e.setIntegerValueField(f(134), value: phase)
    e.setIntegerValueField(f(123), value: 1)   // horizontal
    e.setIntegerValueField(f(165), value: 1)
    e.setDoubleValueField(f(124), value: progress)
    e.setIntegerValueField(f(135), value: Int64(Float(progress).bitPattern))
    let g = CGEvent(source: nil)!; g.setIntegerValueField(f(55), value: 29)
    e.post(tap: .cgSessionEventTap); g.post(tap: .cgSessionEventTap)
  }
  post(1, 0)
  for i in 1...20 { post(2, dir * 0.015 * Double(i)); usleep(16000) }
  for i in stride(from: 20, through: 0, by: -2) { post(2, dir * 0.015 * Double(i)); usleep(16000) }
  post(8, 0)
}
func moveTo(_ y: CGFloat, steps: Int = 12) {
  let x: CGFloat = screen.midX - 300
  let fromY = screen.maxY - NSEvent.mouseLocation.y
  for i in 1...steps {
    let yy = fromY + (y - fromY) * CGFloat(i) / CGFloat(steps)
    let e = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: x, y: yy), mouseButton: .left)!
    e.post(tap: .cghidEventTap)
    usleep(15000)
  }
}
func mark(_ s: String) { lock.lock(); rows.append(String(format: "%.3f", Date().timeIntervalSince(start)) + ",MARK," + s); lock.unlock() }
func pause(_ s: Double) { usleep(UInt32(s * 1_000_000)) }

typealias NotifyProc = @convention(c) (UInt32, UnsafeMutableRawPointer?, Int, UnsafeMutableRawPointer?) -> Void
typealias RegisterFn = @convention(c) (NotifyProc, UInt32, UnsafeMutableRawPointer?) -> Int32
let register = unsafeBitCast(dlsym(h, "SLSRegisterNotifyProc")!, to: RegisterFn.self)
let evproc: NotifyProc = { type, _, _, _ in mark("event \(type)") }
for e: UInt32 in [1401, 1508, 1329, 804, 806, 807, 808, 815, 816, 817, 818] { _ = register(evproc, e, nil) }
typealias ReqFn = @convention(c) (Int32, UnsafePointer<UInt32>, Int32) -> Int32
let request = unsafeBitCast(dlsym(h, "SLSRequestNotificationsForWindows")!, to: ReqFn.self)
do {
  let all = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
  var ids = all.filter { let l = ($0[kCGWindowLayer as String] as? Int) ?? 0; return l == 25 || l == 24 }
    .compactMap { ($0[kCGWindowNumber as String] as? Int).map(UInt32.init) }
  let r = request(cid, &ids, Int32(ids.count))
  print("requested", ids.count, "result", r)
}
// window-server callbacks need a running loop: pump it from a helper thread? They arrive on the main run loop,
// so the driver below runs on a background thread while main runs the loop.
// plan from args: e.g. "L L R R R L" ; reveal in full-screen Spaces
Thread.detachNewThread {
let plan = CommandLine.arguments.dropFirst()
moveTo(400); pause(1.0)
for step in plan {
  mark("switch \(step)")
  if step == "BR" || step == "BL" { bounce(step == "BR" ? 1 : -1); pause(1.2); continue }
  key(step == "L" ? 123 : 124)
  pause(1.4)
  let (_, type) = currentSpace()
  if type == 4 && CommandLine.arguments.count > 0 && ProcessInfo.processInfo.environment["NOREVEAL"] == nil {
    for n in 1...2 {
      mark("reveal \(n)")
      moveTo(0, steps: 10)
      // keep nudging at the top so macOS reveals
      for _ in 0..<8 { moveTo(0, steps: 1); pause(0.05) }
      pause(1.2)
      mark("leave \(n)")
      moveTo(400, steps: 10)
      pause(1.2)
    }
  } else {
    pause(0.8)
  }
}
pause(0.5)
running = false
pause(0.1)
lock.lock()
try! rows.joined(separator: "\n").write(toFile: "run.csv", atomically: true, encoding: .utf8)
print("rows", rows.count)
exit(0)

}
NSApplication.shared.setActivationPolicy(.prohibited); NSApp.run()
