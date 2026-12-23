import Cocoa
// prints the top normal window owner every time it changes, for N seconds
let n = Double(CommandLine.arguments[1])!; var last=""; let t0=Date()
while Date().timeIntervalSince(t0) < n {
  let l = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as! [[String: Any]]
  var top=""; for w in l where (w["kCGWindowLayer"] as? Int) == 0 { let o = w["kCGWindowOwnerName"] as! String; if o.hasPrefix("T3") || o == "Dia" { top=o; break } }
  if top != last { print(String(format:"%.3f",Date().timeIntervalSince(t0)), top); fflush(stdout); last=top }
  usleep(5000) }
