import Cocoa
// usage: axhit x y [press]  -> element at point, its ancestors, and actions
let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "company.thebrowser.dia").first!.processIdentifier
let app = AXUIElementCreateApplication(pid)
func a(_ e: AXUIElement,_ k:String)->AnyObject?{var v:AnyObject?; AXUIElementCopyAttributeValue(e,k as CFString,&v); return v}
func s(_ e: AXUIElement,_ k:String)->String{ if let v=a(e,k){return "\(v)"}; return "" }
var el:AXUIElement?; let r=AXUIElementCopyElementAtPosition(app, Float(CommandLine.arguments[1])!, Float(CommandLine.arguments[2])!, &el)
guard r == .success, var e = el else { print("hit fail", r.rawValue); exit(1) }
if CommandLine.arguments.count>3 { print("press", AXUIElementPerformAction(e, "AXPress" as CFString).rawValue) }
while true { var n:CFArray?; AXUIElementCopyActionNames(e,&n); print(s(e,"AXRole"), s(e,"AXSubrole"), "t="+s(e,"AXTitle"), "d="+s(e,"AXDescription"), n as? [String] ?? [])
  guard let p=a(e,"AXParent") else {break}; e = p as! AXUIElement; if s(e,"AXRole")=="AXApplication" {break} }
