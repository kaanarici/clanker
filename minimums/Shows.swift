// Shows <pid>: whether that app has a window on the desktop in view.
import AppKit
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
print(list.contains { $0[kCGWindowOwnerPID as String] as? Int == Int(CommandLine.arguments[1]) && $0[kCGWindowLayer as String] as? Int == 0 } ? "yes" : "no")
