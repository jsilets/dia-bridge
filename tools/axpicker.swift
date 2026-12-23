import Cocoa
// usage: axpicker <x> <y> dump | tab <Emoji|Icon> | pick <description> | clear | cancel
// Finds the icon picker popover by AX hit-test at a point inside it. No clicks.
let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "company.thebrowser.dia").first!.processIdentifier
let app = AXUIElementCreateApplication(pid)
func a(_ e: AXUIElement,_ k:String)->AnyObject?{var v:AnyObject?; AXUIElementCopyAttributeValue(e,k as CFString,&v); return v}
func s(_ e: AXUIElement,_ k:String)->String{ if let v=a(e,k){return "\(v)"}; return "" }
let A=CommandLine.arguments
let target = (A[3]=="menu"||A[3]=="menulist"||A[3]=="menucancel") ? "AXMenu" : "AXPopover"
var el:AXUIElement?; guard AXUIElementCopyElementAtPosition(app, Float(A[1])!, Float(A[2])!, &el) == .success, var e=el else { print("no element"); exit(1) }
while s(e,"AXRole") != target { guard let p=a(e,"AXParent") else { print("no "+target); exit(1) }; e = p as! AXUIElement }
let pop=e; var all:[AXUIElement]=[]
func walk(_ x:AXUIElement){ all.append(x); if let k=a(x,"AXChildren") as? [AXUIElement] { k.forEach(walk) } }
walk(pop)
func press(_ x:AXUIElement,_ act:String="AXPress"){ print(act, s(x,"AXRole"), s(x,"AXDescription"), AXUIElementPerformAction(x, act as CFString).rawValue) }
switch A[3] {
case "dump": for x in all { var p=CGPoint.zero; if let v=a(x,"AXPosition") { AXValueGetValue(v as! AXValue, .cgPoint, &p) }; print(s(x,"AXRole"), s(x,"AXDescription"), s(x,"AXHelp"), Int(p.x), Int(p.y)) }
case "pressat": let i=Int(A[4])!; let b=all.filter{ s($0,"AXRole")=="AXButton" }; press(b[i])
case "tab": if let x=all.first(where:{ s($0,"AXRole")=="AXRadioButton" && s($0,"AXDescription")==A[4] }) { press(x) } else { print("tab not found") }
case "pick": if let x=all.first(where:{ s($0,"AXRole")=="AXButton" && s($0,"AXDescription")==A[4] }) { press(x) } else { print("icon not found") }
case "clear": let b=all.filter{ s($0,"AXRole")=="AXButton" }; print(b.prefix(3).map{s($0,"AXDescription")})
  if let x=b.first(where:{ s($0,"AXDescription").isEmpty }) { press(x) } else { print("no clear button") }
case "menulist": for x in all where s(x,"AXRole")=="AXMenuItem" { print(s(x,"AXTitle")) }
case "menu": if let x=all.first(where:{ s($0,"AXRole")=="AXMenuItem" && A[4].split(separator:"|").contains(Substring(s($0,"AXTitle"))) }) { press(x) } else { print("item not found") }
case "cancel": press(pop,"AXCancel")
case "menucancel": press(pop,"AXCancel")
default: print("bad mode") }
