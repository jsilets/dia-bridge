import Cocoa
// usage: bgclick2 <screenX> <screenY> <windowId> <left|right> [nokey]
// Background click into Dia: focus-without-raise key records, hover + off-screen primer, then the click.
// Posted with SLEventPostToPid and CGEventPostToPid. The real cursor does not move and the front app does not change.
let a = CommandLine.arguments
let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "company.thebrowser.dia").first!.processIdentifier
let pt = CGPoint(x: Double(a[1])!, y: Double(a[2])!); let wid = UInt32(a[3])!; let right = a[4] == "right"; let doKey = !(a.count > 5 && a[5] == "nokey")
dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW | RTLD_GLOBAL)
let H = UnsafeMutableRawPointer(bitPattern: -2)
func sym<T>(_ n: String, _ t: T.Type) -> T { unsafeBitCast(dlsym(H, n)!, to: t) }
let setLoc = sym("CGEventSetWindowLocation", (@convention(c) (CGEvent, CGPoint) -> Void).self)
let setInt = sym("SLEventSetIntegerValueField", (@convention(c) (CGEvent, UInt32, Int64) -> Void).self)
let skyPost = sym("SLEventPostToPid", (@convention(c) (pid_t, CGEvent) -> Void).self)
let postRec = sym("SLPSPostEventRecordTo", (@convention(c) (UnsafeRawPointer, UnsafePointer<UInt8>) -> Int32).self)
let getPSN = sym("GetProcessForPID", (@convention(c) (pid_t, UnsafeMutableRawPointer) -> Int32).self)
var psn = [UInt32](repeating: 0, count: 2); _ = psn.withUnsafeMutableBytes { getPSN(pid, $0.baseAddress!) }
func rec(kind: UInt8, marker: UInt8?, makeKey: Bool) -> [UInt8] {
  var r = [UInt8](repeating: 0, count: 0xf8); r[0x04] = 0xf8; r[0x08] = kind
  withUnsafeBytes(of: wid.littleEndian) { for i in 0..<4 { r[0x3c+i] = $0[i] } }
  if let m = marker { r[0x8a] = m }; if makeKey { r[0x3a] = 0x10; for i in 0x20..<0x30 { r[i] = 0xff } }; return r }
if doKey { for (i, r) in [rec(kind: 0x0d, marker: 0x01, makeKey: false), rec(kind: 0x01, marker: nil, makeKey: true), rec(kind: 0x02, marker: nil, makeKey: true)].enumerated() {
  _ = psn.withUnsafeBytes { p in r.withUnsafeBufferPointer { postRec(p.baseAddress!, $0.baseAddress!) } }; if i == 0 { usleep(120000) } } }
let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(wid)) as! [[String: Any]])[0]["kCGWindowBounds"] as! [String: Any]
let ox = info["X"] as! Double, oy = info["Y"] as! Double, wh = info["Height"] as! Double; let flip = ProcessInfo.processInfo.environment["FLIP"] != nil
let group = Int64.random(in: 1...Int64(Int32.max))
let src = CGEventSource(stateID: .privateState)
func send(_ t: CGEventType, _ p: CGPoint, phase: Int64, state: Int64, btn: Int64) {
  let e = CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: p, mouseButton: btn == 1 ? .right : .left)!
  e.flags = []; setInt(e, 0, phase); setInt(e, 1, state); setInt(e, 3, btn); setInt(e, 7, 3); setInt(e, 40, Int64(pid)); setInt(e, 51, Int64(wid))
  setInt(e, 58, group); setInt(e, 91, Int64(wid)); setInt(e, 92, Int64(wid)); setLoc(e, CGPoint(x: p.x - ox, y: flip ? wh - (p.y - oy) : p.y - oy))
  e.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); skyPost(pid, e); e.postToPid(pid) }
send(.mouseMoved, pt, phase: 2, state: 0, btn: 0); usleep(15000)
let off = CGPoint(x: -1, y: -1)
send(.leftMouseDown, off, phase: 1, state: 1, btn: 0); usleep(1000); send(.leftMouseUp, off, phase: 2, state: 1, btn: 0); usleep(100000)
send(right ? .rightMouseDown : .leftMouseDown, pt, phase: 3, state: 1, btn: right ? 1 : 0); usleep(1000)
send(right ? .rightMouseUp : .leftMouseUp, pt, phase: 3, state: 1, btn: right ? 1 : 0)
print("sent")
