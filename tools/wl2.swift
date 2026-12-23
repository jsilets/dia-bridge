import Cocoa
let l = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String:Any]]
for w in l { if (w[kCGWindowOwnerName as String] as? String) == "Dia" { let b=w[kCGWindowBounds as String] as! [String:Double]; print(w[kCGWindowNumber as String]!, w[kCGWindowLayer as String]!, Int(b["X"]!), Int(b["Y"]!), Int(b["Width"]!), Int(b["Height"]!)) } }
