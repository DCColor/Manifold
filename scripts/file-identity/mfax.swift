// mfax: drive one Manifold build by PID through Accessibility only. No keystrokes, no pointer.
//   mfax <pid> wins                                   list windows: index | title | x,y | w x h | main
//   mfax <pid> tree <win> [depth]                     dump a window's AX tree (never walks into AXMenu)
//   mfax <pid> menu <Bar> <Item> [<Sub>...]           press a menu-bar item by title path ("*" suffix = prefix match)
//   mfax <pid> menustate <Bar> <Item> [<Sub>...]      print enabled / mark of a menu-bar item, press nothing
//   mfax <pid> menulist <Bar> [<Sub>...]              list item titles of a menu (opens it for AX: not for the NDI menu)
//   mfax <pid> press <win> <label>                    AXPress the first non-menu element whose title/desc/help == label
//   mfax <pid> pick <win> <label> <Item> [<Sub>...]   open an in-window menu button (title/desc/help == label), press a path
//   mfax <pid> picklist <win> <label> [<Sub>...]      list the items of an in-window menu button's menu, then cancel it
//   mfax <pid> size <win> <w> <h> | pos <win> <x> <y> | raise <win>
// <win> is an index into AXWindows (0 = frontmost) or a title substring.
import AppKit
import ApplicationServices

let a = CommandLine.arguments
guard a.count >= 3, let pid = pid_t(a[1]) else { print("usage: mfax <pid> <verb> ..."); exit(2) }
let app = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(app, 10)

func attr(_ e: AXUIElement, _ n: String) -> AnyObject? { var v: AnyObject?; return AXUIElementCopyAttributeValue(e, n as CFString, &v) == .success ? v : nil }
func str(_ e: AXUIElement, _ n: String) -> String { (attr(e, n) as? String) ?? "" }
func kids(_ e: AXUIElement) -> [AXUIElement] { (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }
func labels(_ e: AXUIElement) -> [String] { [str(e, kAXTitleAttribute), str(e, kAXDescriptionAttribute), str(e, kAXHelpAttribute)] }
func fail(_ s: String, _ code: Int32 = 3) -> Never { print("FAIL \(s)"); exit(code) }
func windows() -> [AXUIElement] { (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? [] }
func window(_ spec: String) -> AXUIElement {
    let ws = windows()
    if let i = Int(spec) { guard i < ws.count else { fail("no window \(spec) (\(ws.count) windows)") }; return ws[i] }
    guard let w = ws.first(where: { str($0, kAXTitleAttribute).contains(spec) }) else { fail("no window titled *\(spec)*") }
    return w
}
func point(_ e: AXUIElement, _ n: String) -> CGPoint { var p = CGPoint.zero; if let v = attr(e, n) { AXValueGetValue(v as! AXValue, .cgPoint, &p) }; return p }
func size(_ e: AXUIElement) -> CGSize { var s = CGSize.zero; if let v = attr(e, kAXSizeAttribute) { AXValueGetValue(v as! AXValue, .cgSize, &s) }; return s }
func matches(_ title: String, _ want: String) -> Bool {
    if want.hasSuffix("*") { return title.hasPrefix(String(want.dropLast())) }
    return title == want
}
func find(_ e: AXUIElement, depth: Int = 0, _ m: (AXUIElement) -> Bool) -> AXUIElement? {
    if depth > 60 { return nil }
    let role = str(e, kAXRoleAttribute)
    if role == "AXMenu" || role == "AXMenuBar" { return nil }
    if m(e) { return e }
    for c in kids(e) { if let f = find(c, depth: depth + 1, m) { return f } }
    return nil
}
// Walk a menu (AXMenu) by titles; returns the final AXMenuItem.
func walk(_ menu: AXUIElement, _ path: ArraySlice<String>) -> AXUIElement {
    var cur = menu
    var item: AXUIElement? = nil
    for (i, t) in path.enumerated() {
        let items = kids(cur).filter { str($0, kAXRoleAttribute) == "AXMenuItem" }
        guard let it = items.first(where: { matches(str($0, kAXTitleAttribute), t) }) else {
            fail("no menu item '\(t)'; have: \(items.map { str($0, kAXTitleAttribute) }.filter { !$0.isEmpty })")
        }
        item = it
        if i < path.count - 1 { guard let sub = kids(it).first(where: { str($0, kAXRoleAttribute) == "AXMenu" }) else { fail("'\(t)' has no submenu") }; cur = sub }
    }
    return item!
}
func barMenu(_ title: String) -> AXUIElement {
    guard let bar = attr(app, kAXMenuBarAttribute) else { fail("no menu bar") }
    let items = kids(bar as! AXUIElement)
    guard let bi = items.first(where: { matches(str($0, kAXTitleAttribute), title) }) else { fail("no menu bar item '\(title)'; have \(items.map { str($0, kAXTitleAttribute) })") }
    guard let m = kids(bi).first(where: { str($0, kAXRoleAttribute) == "AXMenu" }) else { fail("'\(title)' has no menu") }
    return m
}
func state(_ it: AXUIElement) -> String {
    let en = (attr(it, kAXEnabledAttribute) as? Bool) ?? false
    let mark = str(it, "AXMenuItemMarkChar")
    return "enabled=\(en) mark=\(mark.isEmpty ? "-" : mark)"
}
func press(_ e: AXUIElement) -> AXError { AXUIElementPerformAction(e, kAXPressAction as CFString) }

let verb = a[2]
switch verb {
case "wins":
    for (i, w) in windows().enumerated() {
        let p = point(w, kAXPositionAttribute), s = size(w)
        print("\(i) | \(str(w, kAXTitleAttribute)) | \(Int(p.x)),\(Int(p.y)) | \(Int(s.width))x\(Int(s.height)) | main=\((attr(w, kAXMainAttribute) as? Bool) ?? false) | sub=\(str(w, kAXSubroleAttribute))")
    }
case "tree":
    let w = window(a[3]); let maxD = a.count > 4 ? Int(a[4])! : 30
    func dump(_ e: AXUIElement, _ d: Int) {
        let role = str(e, kAXRoleAttribute)
        var v = ""; if let val = attr(e, kAXValueAttribute) { v = "\(val)".replacingOccurrences(of: "\n", with: " ") }
        if v.count > 80 { v = String(v.prefix(80)) + "…" }
        let en = (attr(e, kAXEnabledAttribute) as? Bool).map { $0 ? "" : " [disabled]" } ?? ""
        print(String(repeating: "  ", count: d) + "\(role) t=\(str(e, kAXTitleAttribute)) d=\(str(e, kAXDescriptionAttribute)) h=\(str(e, kAXHelpAttribute)) v=\(v)\(en)")
        if role == "AXMenu" || d >= maxD { return }
        for c in kids(e) { dump(c, d + 1) }
    }
    dump(w, 0)
case "menu", "menustate":
    guard a.count >= 5 else { fail("menu <Bar> <Item>...", 2) }
    let it = walk(barMenu(a[3]), a[4...])
    let st = state(it)
    if verb == "menustate" { print(st); exit(0) }
    guard (attr(it, kAXEnabledAttribute) as? Bool) ?? false else { print("DISABLED \(st)"); exit(4) }
    let r = press(it)
    print("pressed \(a[3...].joined(separator: " > ")) (\(st)) ax=\(r.rawValue)")
    exit(r == .success ? 0 : 5)
case "menulist":
    var m = barMenu(a[3])
    if a.count > 4 { let it = walk(m, a[4...]); guard let sub = kids(it).first(where: { str($0, kAXRoleAttribute) == "AXMenu" }) else { fail("no submenu") }; m = sub }
    for it in kids(m) where str(it, kAXRoleAttribute) == "AXMenuItem" {
        let t = str(it, kAXTitleAttribute); if t.isEmpty { continue }
        let hasSub = kids(it).contains { str($0, kAXRoleAttribute) == "AXMenu" }
        print("\(t)\(hasSub ? " ▸" : "") | \(state(it))")
    }
case "press":
    let w = window(a[3]); let want = a[4]
    guard let e = find(w, { labels($0).contains(want) && str($0, kAXRoleAttribute) != "AXStaticText" }) else { fail("no element labelled '\(want)'") }
    let r = press(e); print("pressed \(str(e, kAXRoleAttribute)) '\(want)' ax=\(r.rawValue)"); exit(r == .success ? 0 : 5)
case "pick", "picklist":
    let w = window(a[3]); var want = a[4]; var nth = 0
    if let at = want.firstIndex(of: "@"), let n = Int(want[..<at]) { nth = n; want = String(want[want.index(after: at)...]) }
    var found: [AXUIElement] = []
    func collect(_ e: AXUIElement, _ d: Int) {
        if d > 60 { return }
        let role = str(e, kAXRoleAttribute)
        if role == "AXMenu" || role == "AXMenuBar" { return }
        if ["AXMenuButton", "AXPopUpButton"].contains(role) && labels(e).contains(where: { matches($0, want) }) { found.append(e) }
        for c in kids(e) { collect(c, d + 1) }
    }
    collect(w, 0)
    guard nth < found.count else { fail("no menu button '\(want)' #\(nth) (\(found.count) found)") }
    let mb = found[nth]
    _ = press(mb)
    var menu: AXUIElement? = nil
    for _ in 0..<30 { if let m = kids(mb).first(where: { str($0, kAXRoleAttribute) == "AXMenu" }) { menu = m; break }; usleep(100_000) }
    guard let menu else { fail("menu of '\(want)' did not open") }
    if verb == "picklist" {
        var m = menu
        if a.count > 5 { let it = walk(m, a[5...]); if let sub = kids(it).first(where: { str($0, kAXRoleAttribute) == "AXMenu" }) { m = sub } }
        for it in kids(m) {
            let t = str(it, kAXTitleAttribute); if t.isEmpty { continue }
            let hasSub = kids(it).contains { str($0, kAXRoleAttribute) == "AXMenu" }
            print("\(t)\(hasSub ? " ▸" : "") | \(state(it))")
        }
        _ = AXUIElementPerformAction(menu, "AXCancel" as CFString); exit(0)
    }
    guard a.count > 5 else { _ = AXUIElementPerformAction(menu, "AXCancel" as CFString); fail("pick needs an item", 2) }
    let items = a[5...]
    // a failed walk must not leave the menu open
    let flat = kids(menu)
    _ = flat
    var cur = menu; var target: AXUIElement? = nil
    for (i, t) in items.enumerated() {
        let its = kids(cur).filter { str($0, kAXRoleAttribute) == "AXMenuItem" }
        guard let it = its.first(where: { matches(str($0, kAXTitleAttribute), t) }) else {
            _ = AXUIElementPerformAction(menu, "AXCancel" as CFString)
            fail("no item '\(t)'; have: \(its.map { str($0, kAXTitleAttribute) }.filter { !$0.isEmpty })")
        }
        target = it
        if i < items.count - 1 { guard let sub = kids(it).first(where: { str($0, kAXRoleAttribute) == "AXMenu" }) else { _ = AXUIElementPerformAction(menu, "AXCancel" as CFString); fail("no submenu '\(t)'") }; cur = sub }
    }
    let st = state(target!)
    guard (attr(target!, kAXEnabledAttribute) as? Bool) ?? false else { _ = AXUIElementPerformAction(menu, "AXCancel" as CFString); print("DISABLED \(st)"); exit(4) }
    let r = press(target!); print("picked \(want) > \(items.joined(separator: " > ")) (\(st)) ax=\(r.rawValue)")
    usleep(200_000)
    if kids(mb).contains(where: { str($0, kAXRoleAttribute) == "AXMenu" }) { _ = AXUIElementPerformAction(menu, "AXCancel" as CFString) }
    exit(r == .success ? 0 : 5)
case "size", "pos":
    let w = window(a[3]); var v = CGPoint(x: Double(a[4])!, y: Double(a[5])!); var s = CGSize(width: v.x, height: v.y)
    let r: AXError = verb == "size" ? AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &s)!)
                                    : AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &v)!)
    print("\(verb) ax=\(r.rawValue) now \(size(w))"); exit(r == .success ? 0 : 5)
case "wid":
    // CGWindowIDs of this pid's on-screen windows, with title and bounds (for screencapture -l)
    let info = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
    for w in info where (w[kCGWindowOwnerPID as String] as? Int32) == pid && (w[kCGWindowLayer as String] as? Int) == 0 {
        let b = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
        print("\(w[kCGWindowNumber as String] ?? 0) | \(w[kCGWindowName as String] ?? "") | \(b["X"] ?? 0),\(b["Y"] ?? 0) \(b["Width"] ?? 0)x\(b["Height"] ?? 0)")
    }
case "frame":
    let w = window(a[3]); let want = a[4]
    guard let e = find(w, { labels($0).contains(where: { matches($0, want) }) }) else { fail("no element '\(want)'") }
    let p = point(e, kAXPositionAttribute), s = size(e), wp = point(w, kAXPositionAttribute), ws = size(w)
    print("\(Int(p.x)) \(Int(p.y)) \(Int(s.width)) \(Int(s.height)) win \(Int(wp.x)) \(Int(wp.y)) \(Int(ws.width)) \(Int(ws.height))")
case "raise":
    let w = window(a[3]); _ = AXUIElementPerformAction(w, kAXRaiseAction as CFString)
    _ = AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue); print("raised")
default:
    fail("unknown verb \(verb)", 2)
}
