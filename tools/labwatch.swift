import Cocoa
// labwatch SECONDS BUNDLE_ID: prints each change in (a) the front app and (b) the on-screen windows of
// the app with BUNDLE_ID whose alpha is above 0. A lab must print "front=<not lab>" and "seen=0" only.
let n = Double(CommandLine.arguments[1])!, bid = CommandLine.arguments[2]; var last = ""; let t0 = Date()
while Date().timeIntervalSince(t0) < n {
  let pids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: bid).map { $0.processIdentifier })
  let l = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]]
  let seen = l.filter { pids.contains(($0["kCGWindowOwnerPID"] as? Int32) ?? -1) && (($0["kCGWindowAlpha"] as? Double) ?? 0) > 0 }
  let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
  let s = "front=\(front) labRunning=\(!pids.isEmpty) seen=\(seen.count)" + seen.map { " [\($0["kCGWindowName"] ?? "") a=\($0["kCGWindowAlpha"]!) layer=\($0["kCGWindowLayer"]!)]" }.joined()
  if s != last { print(String(format: "%.2f", Date().timeIntervalSince(t0)), s); fflush(stdout); last = s }
  usleep(30000) }
