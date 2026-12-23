import Cocoa
// usage: axfocus show | commit "<text>" | cancel  -- acts on Dia's focused element (the inline rename field)
let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "company.thebrowser.dia").first!.processIdentifier
let app = AXUIElementCreateApplication(pid)
func a(_ e: AXUIElement,_ k:String)->AnyObject?{var v:AnyObject?; AXUIElementCopyAttributeValue(e,k as CFString,&v); return v}
func s(_ e: AXUIElement,_ k:String)->String{ if let v=a(e,k){return "\(v)"}; return "" }
guard let f=a(app,"AXFocusedUIElement") else { print("none"); exit(0) }
let e=f as! AXUIElement; var n:CFArray?; AXUIElementCopyActionNames(e,&n)
print("focused", s(e,"AXRole"), "v="+s(e,"AXValue").prefix(40), n as? [String] ?? [])
let A=CommandLine.arguments
if A[1]=="commit", s(e,"AXRole")=="AXTextField" { print("set", AXUIElementSetAttributeValue(e,"AXValue" as CFString, A[2] as CFString).rawValue); print("confirm", AXUIElementPerformAction(e,"AXConfirm" as CFString).rawValue) }
if A[1]=="cancel" { print("cancel", AXUIElementPerformAction(e,"AXCancel" as CFString).rawValue) }
