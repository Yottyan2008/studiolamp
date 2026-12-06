import Foundation
import CoreGraphics
import ApplicationServices
import AppKit
import IOKit
import IOKit.hid

func inputMonitoringAccessName(_ rawValue: Int) -> String {
    switch rawValue {
    case 0: return "granted"
    case 1: return "denied"
    default: return "notDetermined"
    }
}

// TouchBridge menu bar app (Phase 2 app packaging, 2026-10-29)
// Derived from src/touch_bridge.swift (CLI prototype). The gesture engine is
// unchanged; this file wraps it in an NSApplication with:
//   - menu bar status item: state line, enable ON/OFF, permission guidance,
//     open log, quit
//   - logging to ~/Library/Logs/TouchBridge.log
//   - FR-17 retry: cursor hiding is retried from this proper app process
//     (from a Terminal CLI process all three hide methods were ignored).
// D-02: app name "TouchBridge" (from the requirements' working title).
// D-03: ad-hoc signed for now; a stable self-signed identity is the follow-up
//       (ad-hoc rebuilds change the cdhash, so TCC grants may need redoing).

// ---- logging ----
let logPath = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Logs/StudioLamp.log")
var logHandle: FileHandle? = {
    let dir = (logPath as NSString).deletingLastPathComponent
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    if !FileManager.default.fileExists(atPath: logPath) {
        FileManager.default.createFile(atPath: logPath, contents: nil)
    }
    let h = FileHandle(forWritingAtPath: logPath)
    // Without this seek, every launch overwrote the log from offset 0,
    // scrambling the chronology (found by Claude, 2026-10-30).
    h?.seekToEndOfFile()
    return h
}()

let logDateFmt: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = .current
    f.dateFormat = "yyyy-MM-dd HH:mm:ss ZZZZZ"
    return f
}()

func logLine(_ s: String) {
    let line = "[\(logDateFmt.string(from: Date()))] " + s + "\n"
    if let h = logHandle, let d = line.data(using: .utf8) {
        h.write(d)
    }
    FileHandle.standardOutput.write(line.data(using: .utf8)!)
}

func now() -> Double { CFAbsoluteTimeGetCurrent() }

// ---- constants (device facts measured in Phase 1) ----
let DEV_MAX_X = 2624.0
let DEV_MAX_Y = 1856.0
let MOVE_THRESH: Double = 10
let DECIDE_DIST: Double = 42
let EDGE_DECIDE: Double = 16
var LONGPRESS_SEC = 1.0
var HOLD_ARM_SEC = 0.40   // still-hold time after which a pending contact is drag-armed (stage B; 0.50 trialled, 0.35 also fine, user chose 0.40 for margin 2026-10-30)
var DTAP_WINDOW = 0.38   // aligned to --dclick-interval when that is given (addendum B4)
let DTAP_DIST: Double = 40
var DTAP_HOLD_SEC = 0.25   // was 0.09: ate double-tap opens (addendum B2); --dtap-hold= overrides
let EDGE_BAND: Double = 64
// A window title bar sits inside the top edge band. While the menu bar is VISIBLE the
// swipe has nothing to reveal, so starting on a title bar means "move the window": only
// the thin strip at the very top edge still counts as a menu-bar swipe. While the menu
// bar is HIDDEN (full-screen apps, auto-hide) the swipe is the only way to bring it back,
// and a full-screen window's "title bar" is not visible, so the whole band counts.
// (12 pt for the thin strip; 26 pt made window drags near the top turn into swipes.)
let EDGE_MENU_TITLE_BAND: Double = 12

func menuBarIsVisible(displayID: CGDirectDisplayID) -> Bool {
    for sc in NSScreen.screens {
        if let n = sc.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber, n.uint32Value == displayID {
            return sc.frame.maxY - sc.visibleFrame.maxY > 1
        }
    }
    return true
}
// Stage F: the top-right corner zone. 160 pt in from the right edge (the
// spec's corner width) and the same 64 pt band from the top as the menu bar.
let EDGE_CORNER_W: Double = 160
// Stage F: one edge action per contact, and never twice within this long
// (shared by the right-edge and corner actions; see fireEdgeAction).
let EDGE_ACTION_COOLDOWN: Double = 1.0
let EDGE_OUT_BAND: Double = 8   // finger back within this of the edge = "slid out"
let DOCK_STRIP: Double = 96     // bottom band treated as "over the Dock" once summoned
let SCROLL_SCALE = 1.0
let TITLEBAR_H: Double = 28

// ---- target display selection ----
func pickTargetDisplay() -> (id: CGDirectDisplayID, rect: CGRect)? {
    var count: UInt32 = 0
    CGGetActiveDisplayList(0, nil, &count)
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    CGGetActiveDisplayList(count, &ids, &count)
    var fallback: (CGDirectDisplayID, CGRect)? = nil
    for id in ids {
        let b = CGDisplayBounds(id)
        if CGDisplayVendorNumber(id) == 19083 && CGDisplayModelNumber(id) == 257 {
            return (id, b)
        }
        if CGDisplayIsMain(id) == 0 && b.size.width == 1920 && b.size.height == 1080 {
            fallback = (id, b)
        }
    }
    if let f = fallback { return f }
    return nil
}

func isTitleBarPoint(_ p: CGPoint) -> Bool {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
        return false
    }
    for w in list {
        if let layer = w[kCGWindowLayer as String] as? Int, layer != 0 { continue }
        guard let bd = w[kCGWindowBounds as String] as? [String: Any],
              let x = bd["X"] as? Double, let y = bd["Y"] as? Double,
              let wd = bd["Width"] as? Double, let ht = bd["Height"] as? Double else { continue }
        let r = CGRect(x: x, y: y, width: wd, height: ht)
        if r.contains(p) {
            return (p.y - r.origin.y) < TITLEBAR_H
        }
    }
    return false
}

// ---- Stage H: window border / corner snapping (finger-sized resize) ----
// Measured with tests/resize_probe.swift: a synthesized drag grabs a window
// edge only within about -2...+2 pt of the frame edge and a corner only
// 0...+10 pt inside it. A fingertip is 20-30 pt wide, so the press point is
// snapped onto the border (or 4 pt inside a corner). The top edge and the
// top-left corner are never snapped (title bar and traffic lights).
let RESIZE_EDGE_SNAP: Double = 20
let RESIZE_CORNER_SNAP: Double = 28
let RESIZE_CORNER_INSET: Double = 4
let resizeSnapOn: Bool = !CommandLine.arguments.contains("--resize-snap=off")

struct ResizeSnap {
    let point: CGPoint        // where to press the mouse button
    let kind: String          // right | left | bottom | br | bl | tr
    let atScreenEdge: Bool    // border coincides with the display edge (maximized etc.)
    let owner: String
}

func findResizeSnap(at p: CGPoint, display rect: CGRect) -> ResizeSnap? {
    guard resizeSnapOn,
          let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
        return nil
    }
    let myPid = Int(ProcessInfo.processInfo.processIdentifier)
    for w in list {
        if let layer = w[kCGWindowLayer as String] as? Int, layer != 0 { continue }
        if let pid = w[kCGWindowOwnerPID as String] as? Int, pid == myPid { continue }
        guard let bd = w[kCGWindowBounds as String] as? [String: Any],
              let x = bd["X"] as? Double, let y = bd["Y"] as? Double,
              let wd = bd["Width"] as? Double, let ht = bd["Height"] as? Double else { continue }
        let b = CGRect(x: x, y: y, width: wd, height: ht)
        if wd < 100 || ht < 60 { continue }
        // A window that covers the whole display (full screen) has no grabbable border.
        // (covers the display; a window that merely has the display's size but sits partly off it is NOT full screen)
        if b.minX <= rect.minX + 2 && b.maxX >= rect.maxX - 2 && b.minY <= rect.minY + 2 && b.maxY >= rect.maxY - 2 { if b.contains(p) { return nil } else { continue } }
        if !b.insetBy(dx: -RESIZE_CORNER_SNAP, dy: -RESIZE_CORNER_SNAP).contains(p) { continue }
        let owner = (w[kCGWindowOwnerName as String] as? String) ?? "?"
        let nearRight = b.maxX >= rect.maxX - 4
        let nearLeft = b.minX <= rect.minX + 4
        let nearBottom = b.maxY >= rect.maxY - 4
        // corners first (top-left excluded)
        let corners: [(String, CGPoint, CGPoint, Bool)] = [
            ("br", CGPoint(x: b.maxX, y: b.maxY), CGPoint(x: b.maxX - RESIZE_CORNER_INSET, y: b.maxY - RESIZE_CORNER_INSET), nearRight || nearBottom),
            ("bl", CGPoint(x: b.minX, y: b.maxY), CGPoint(x: b.minX + RESIZE_CORNER_INSET, y: b.maxY - RESIZE_CORNER_INSET), nearLeft || nearBottom),
            ("tr", CGPoint(x: b.maxX, y: b.minY), CGPoint(x: b.maxX - RESIZE_CORNER_INSET, y: b.minY + RESIZE_CORNER_INSET), nearRight),
        ]
        var best: (Double, ResizeSnap)? = nil
        for (k, c, target, edge) in corners {
            let d = hypot(p.x - c.x, p.y - c.y)
            if d <= RESIZE_CORNER_SNAP, best == nil || d < best!.0 {
                best = (d, ResizeSnap(point: target, kind: k, atScreenEdge: edge, owner: owner))
            }
        }
        if let (_, sn) = best { return sn }
        let yIn = p.y >= b.minY && p.y <= b.maxY
        let xIn = p.x >= b.minX && p.x <= b.maxX
        let yClamped = min(max(p.y, b.minY + 8), b.maxY - 8)
        let xClamped = min(max(p.x, b.minX + 8), b.maxX - 8)
        var edges: [(Double, ResizeSnap)] = []
        if yIn && abs(p.x - b.maxX) <= RESIZE_EDGE_SNAP {
            edges.append((abs(p.x - b.maxX), ResizeSnap(point: CGPoint(x: b.maxX - 1, y: yClamped), kind: "right", atScreenEdge: nearRight, owner: owner)))
        }
        if yIn && abs(p.x - b.minX) <= RESIZE_EDGE_SNAP {
            edges.append((abs(p.x - b.minX), ResizeSnap(point: CGPoint(x: b.minX + 1, y: yClamped), kind: "left", atScreenEdge: nearLeft, owner: owner)))
        }
        if xIn && abs(p.y - b.maxY) <= RESIZE_EDGE_SNAP {
            edges.append((abs(p.y - b.maxY), ResizeSnap(point: CGPoint(x: xClamped, y: b.maxY - 1), kind: "bottom", atScreenEdge: nearBottom, owner: owner)))
        }
        if let e = edges.min(by: { $0.0 < $1.0 }) { return e.1 }
        // Finger is on the body of the topmost window here: nothing below can be grabbed.
        if b.contains(p) { return nil }
    }
    return nil
}

// Quick (no hold) grab: the first movement must run across the border.
func resizeSnapQuickDirectionOK(_ kind: String, dx: Double, dy: Double) -> Bool {
    switch kind {
    case "right", "left": return abs(dx) > 1.5 * abs(dy)
    case "bottom": return abs(dy) > 1.5 * abs(dx)
    default: return true
    }
}

// ---- Stage I: tap-target snapping (small controls, finger-sized hit area) ----
// HIG: enlarge the hit area, not the visual. Taps (not drags/holds) that land
// within a few points of a small control are moved onto it.
//  1. traffic lights: the window's own AXCloseButton/AXMinimizeButton/AXZoomButton
//     frames (positions differ by window style; a hard-coded geometry missed toolbar windows).
//  2. other small controls: if the point is not already on an interactive element,
//     probe 4 points 12 pt away and snap to the nearest small (<= 40x40) one.
// Only AXRole/AXSubrole and position/size are read, never contents.
let tapSnapOn: Bool = !CommandLine.arguments.contains("--tap-snap=off")
let TAPSNAP_TRAFFIC_R: Double = 26   // button spacing is ~23 pt: the nearest center wins
let TAPSNAP_PROBE_R: Double = 12
let TAPSNAP_MAX_SIZE: Double = 40
let TAPSNAP_AX_BUDGET: Double = 0.030
let TAPSNAP_MAX_MOVE: Double = 30
let tapSnapInteractiveRoles: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
    "AXLink", "AXTextField", "AXTextArea", "AXMenuItem", "AXMenuBarItem", "AXTabGroup", "AXSlider", "AXIncrementor",
    "AXComboBox", "AXDisclosureTriangle", "AXSegmentedControl", "AXRadioGroup", "AXColorWell", "AXSwitch", "AXToolbar"]

func tapSnapAXInfo(at p: CGPoint) -> (role: String, subrole: String, frame: CGRect, elem: AXUIElement)? {
    var el: AXUIElement?
    let sys = AXUIElementCreateSystemWide()
    guard AXUIElementCopyElementAtPosition(sys, Float(p.x), Float(p.y), &el) == .success, let e = el else { return nil }
    var role: CFTypeRef?; AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &role)
    var sub: CFTypeRef?; AXUIElementCopyAttributeValue(e, kAXSubroleAttribute as CFString, &sub)
    var posV: CFTypeRef?; var sizeV: CFTypeRef?
    AXUIElementCopyAttributeValue(e, kAXPositionAttribute as CFString, &posV)
    AXUIElementCopyAttributeValue(e, kAXSizeAttribute as CFString, &sizeV)
    var pos = CGPoint.zero, size = CGSize.zero
    if let pv = posV, CFGetTypeID(pv) == AXValueGetTypeID() { AXValueGetValue(pv as! AXValue, .cgPoint, &pos) }
    if let sv = sizeV, CFGetTypeID(sv) == AXValueGetTypeID() { AXValueGetValue(sv as! AXValue, .cgSize, &size) }
    return (role as? String ?? "", sub as? String ?? "", CGRect(origin: pos, size: size), e)
}

/// Returns the point a tap at `p` should be moved to, or nil to leave it alone.
func tapSnapTarget(for p: CGPoint, display rect: CGRect) -> CGPoint? {
    guard tapSnapOn else { return nil }
    let t0 = now()
    let trusted = AXIsProcessTrusted()
    // 1. traffic lights. Their position depends on the window style (toolbar windows
    //    put 16 pt buttons at x=18/41/64, y=18 from the window's top-left), so the
    //    window's own AXCloseButton/AXMinimizeButton/AXZoomButton frames are read.
    //    Only when the point is in a window's top-left corner (cheap CGWindowList check).
    if trusted, let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
        let myPid = Int(ProcessInfo.processInfo.processIdentifier)
        var inCorner = false
        for w in list {
            if let layer = w[kCGWindowLayer as String] as? Int, layer != 0 { continue }
            if let pid = w[kCGWindowOwnerPID as String] as? Int, pid == myPid { continue }
            guard let bd = w[kCGWindowBounds as String] as? [String: Any],
                  let x = bd["X"] as? Double, let y = bd["Y"] as? Double,
                  let wd = bd["Width"] as? Double, let ht = bd["Height"] as? Double else { continue }
            if wd < 100 || ht < 60 { continue }
            let b = CGRect(x: x, y: y, width: wd, height: ht)
            if !b.insetBy(dx: -10, dy: -10).contains(p) { continue }
            inCorner = (p.x - b.minX) < 170 && (p.y - b.minY) < 90   // topmost window under the finger decides
            break
        }
        if inCorner {
            AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), Float(TAPSNAP_AX_BUDGET))
            if let here = tapSnapAXInfo(at: p) {
                var winRef: CFTypeRef?
                if here.role == "AXWindow" { winRef = here.elem }
                else { AXUIElementCopyAttributeValue(here.elem, "AXWindow" as CFString, &winRef) }
                if let wr = winRef, CFGetTypeID(wr) == AXUIElementGetTypeID() {
                    let win = wr as! AXUIElement
                    var best: (Double, CGPoint, String)? = nil
                    for name in ["AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"] {
                        if now() - t0 > TAPSNAP_AX_BUDGET * 2 { break }
                        var br: CFTypeRef?
                        AXUIElementCopyAttributeValue(win, name as CFString, &br)
                        guard let bref = br, CFGetTypeID(bref) == AXUIElementGetTypeID() else { continue }
                        let be = bref as! AXUIElement
                        var posV: CFTypeRef?; var sizeV: CFTypeRef?
                        AXUIElementCopyAttributeValue(be, kAXPositionAttribute as CFString, &posV)
                        AXUIElementCopyAttributeValue(be, kAXSizeAttribute as CFString, &sizeV)
                        var pos = CGPoint.zero, size = CGSize.zero
                        if let pv = posV, CFGetTypeID(pv) == AXValueGetTypeID() { AXValueGetValue(pv as! AXValue, .cgPoint, &pos) }
                        if let sv = sizeV, CFGetTypeID(sv) == AXValueGetTypeID() { AXValueGetValue(sv as! AXValue, .cgSize, &size) }
                        if size.width <= 0 || size.height <= 0 || size.width > 40 || size.height > 40 { continue }
                        let c = CGPoint(x: pos.x + size.width / 2, y: pos.y + size.height / 2)
                        let d = hypot(p.x - c.x, p.y - c.y)
                        if d <= TAPSNAP_TRAFFIC_R, best == nil || d < best!.0 { best = (d, c, name) }
                    }
                    if let (d, c, name) = best {
                        logLine("TAPSNAP kind=traffic role=\(name) from=(\(Int(p.x)),\(Int(p.y))) to=(\(Int(c.x)),\(Int(c.y))) distPt=\(Int(d)) axMs=\(Int((now() - t0) * 1000))")
                        return c
                    }
                }
            }
        }
    }
    // 2. other small controls (AX, time-boxed)
    guard trusted else { return nil }
    AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), Float(TAPSNAP_AX_BUDGET))
    if let here = tapSnapAXInfo(at: p), tapSnapInteractiveRoles.contains(here.role) { return nil }
    var best: (Double, CGPoint, String)? = nil
    for (dx, dy) in [(TAPSNAP_PROBE_R, 0.0), (-TAPSNAP_PROBE_R, 0.0), (0.0, TAPSNAP_PROBE_R), (0.0, -TAPSNAP_PROBE_R)] {
        if now() - t0 > TAPSNAP_AX_BUDGET { break }
        guard let info = tapSnapAXInfo(at: CGPoint(x: p.x + dx, y: p.y + dy)),
              tapSnapInteractiveRoles.contains(info.role), info.role != "AXToolbar", info.role != "AXTabGroup",
              info.frame.width > 0, info.frame.height > 0,
              info.frame.width <= TAPSNAP_MAX_SIZE, info.frame.height <= TAPSNAP_MAX_SIZE else { continue }
        let c = CGPoint(x: info.frame.midX, y: info.frame.midY)
        let d = hypot(p.x - c.x, p.y - c.y)
        if d <= TAPSNAP_MAX_MOVE, best == nil || d < best!.0 { best = (d, c, info.role) }
    }
    if let (d, c, role) = best {
        logLine("TAPSNAP kind=ax role=\(role) from=(\(Int(p.x)),\(Int(p.y))) to=(\(Int(c.x)),\(Int(c.y))) distPt=\(Int(d)) axMs=\(Int((now() - t0) * 1000))")
        return c
    }
    return nil
}

// ---- SkyLight private API: cursor hiding from a background process ----
// CGDisplayHideCursor assumes a foreground app; TouchBridge is LSUIElement
// and never becomes frontmost, which is the likely reason hiding never
// worked (Claude consultation, 2026-10-29). Setting the connection property
// SetsCursorInBackground first is the known workaround (also used by a
// Raycast extension).
typealias CGSConnectionID = Int32
@_silgen_name("CGSMainConnectionID")
func CGSMainConnectionID() -> CGSConnectionID
@_silgen_name("CGSSetConnectionProperty")
func CGSSetConnectionProperty(_ cid: CGSConnectionID, _ targetCID: CGSConnectionID, _ key: CFString, _ value: CFTypeRef) -> Int32

var cursorBGConfigured = false
func configureCursorInBackground() {
    if cursorBGConfigured { return }
    cursorBGConfigured = true
    let cid = CGSMainConnectionID()
    let rc = CGSSetConnectionProperty(cid, cid, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
    logLine("CURSOR SetsCursorInBackground rc=\(rc)")
}

// ---- event posting ----
let evSrc = CGEventSource(stateID: .hidSystemState)
var lastPostedPos = CGPoint(x: -99999, y: -99999)
var clampRect: CGRect? = nil

var lastClickDownT: Double = 0
var lastClickDownPos = CGPoint.zero
var currentClickCount: Int64 = 0

func postMouse(_ type: CGEventType, _ p: CGPoint, button: CGMouseButton = .left, deltaY: Int64 = 0) {
    guard let e = CGEvent(mouseEventSource: evSrc, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
    if button == .left {
        if type == .leftMouseDown {
            let gap = now() - lastClickDownT
            let prevDist = hypot(p.x - lastClickDownPos.x, p.y - lastClickDownPos.y)
            // Stage D0: this Mac's "double-click speed" is at the fastest
            // setting (com.apple.mouse.doubleClickThreshold = 0.15), so
            // NSEvent.doubleClickInterval returned 0.15 s and the user's
            // natural 157-160 ms double tap fell just outside the window.
            // The synthetic event carries our clickState, so our own
            // counting decides; floor the interval at 0.30 s. The 20 pt
            // position condition and DTAP_WINDOW are unchanged, and the
            // system setting is never written.
            let interval = dclickIntervalOverride ?? max(NSEvent.doubleClickInterval, 0.30)
            if gap <= interval && prevDist <= 20 {
                currentClickCount += 1
            } else {
                currentClickCount = 1
            }
            // Distance filter widened 40 -> 200 pt (stage C2 §3): a double
            // tap on the same icon/file can drift well past 40 pt, which
            // left the B4 sample at n=4. The distance itself is unchanged.
            if lastClickDownT > 0 && gap <= 1.2 && prevDist <= 200 {
                logLine("TAPGAP gapMs=\(Int(gap * 1000)) dist=\(Int(prevDist)) clickCount=\(currentClickCount)")
            }
            lastClickDownT = now()
            lastClickDownPos = p
            e.setIntegerValueField(.mouseEventClickState, value: currentClickCount)
        } else if type == .leftMouseUp || type == .leftMouseDragged {
            if currentClickCount > 0 {
                e.setIntegerValueField(.mouseEventClickState, value: currentClickCount)
            }
        }
    }
    // Events created from the shared .hidSystemState source inherit the
    // current modifier state. After the synthetic Fn+Ctrl+F3 hotkey that
    // state can keep Control, which silently turns every left click into
    // a ctrl-click (= context menu everywhere; menus "follow the finger",
    // cured only by a real mouse click — root cause found 2026-10-30).
    // Always post mouse events with explicitly empty flags, and log what
    // would have been inherited on button presses as proof.
    let inherited = e.flags.rawValue
    e.flags = []
    if type == .leftMouseDown || type == .rightMouseDown {
        logLine("post \(type == .leftMouseDown ? "left" : "right")-down inherited_flags=0x\(String(inherited, radix: 16)) (cleared)")
    }
    if deltaY != 0 { e.setIntegerValueField(.mouseEventDeltaY, value: deltaY) }
    e.post(tap: .cghidEventTap)
    if let r = clampRect {
        lastPostedPos = CGPoint(x: min(max(p.x, r.minX), r.maxX), y: min(max(p.y, r.minY), r.maxY))
    } else {
        lastPostedPos = p
    }
}

func postScroll(dy: Double, dx: Double, at p: CGPoint, phase: Int64 = 2, momentumPhase: Int64 = 0) {
    guard let e = CGEvent(scrollWheelEvent2Source: evSrc, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: 0, wheel3: 0) else { return }
    e.location = p
    // Same hygiene as postMouse: never inherit modifier state.
    e.flags = []
    if !scrollVariantLogged {
        scrollVariantLogged = true
        logLine("SCROLL variant=\(scrollVariant)")
    }
    if phase == 1 { scrollCarryY = 0; scrollCarryX = 0 }
    switch scrollVariant {
    case "classic":
        // Line deltas carry the motion; pixel fields are zeroed FIRST
        // and the line fields written LAST, so the receiver sees the
        // line value only (writing DeltaAxis after pixel deltas erases
        // them -- see the continuous branch). Fractional lines are
        // carried over so slow drags are not rounded away (dy/12 with
        // plain rounding would drop every frame under 6pt).
        e.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: 0)
        e.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: 0)
        e.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: 0)
        e.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: 0)
        let totalY = scrollCarryY + dy
        let totalX = scrollCarryX + dx
        let linesY = (totalY / 12).rounded(.towardZero)
        let linesX = (totalX / 12).rounded(.towardZero)
        scrollCarryY = totalY - linesY * 12
        scrollCarryX = totalX - linesX * 12
        e.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: Int64(linesY))
        e.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: Int64(linesX))
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 0)
    default: // "continuous" / "nophase"
        // ROOT CAUSE (Claude's on-device probe, 2026-10-30): writing
        // the line-delta fields (scrollWheelEventDeltaAxis) AFTER the
        // pixel-delta fields ERASES the pixel deltas on macOS 27.2, so
        // the event arrives carrying zero movement. The old code did
        // exactly that and every continuous scroll was empty. Always
        // write DeltaAxis FIRST, then the pixel deltas. Never reverse.
        e.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: 0)
        e.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: 0)
        e.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: dy)
        e.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: dx)
        e.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(dy.rounded()))
        e.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(dx.rounded()))
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        if scrollVariant == "continuous" {
            if momentumPhase != 0 {
                // Synthesized momentum (finger already lifted): no
                // gesture scroll-phase, only the momentum phase
                // (1=began, 2=changed, 4=ended). FixedPt/Point deltas
                // were already written above, DeltaAxis first -- keep
                // that order.
                e.setIntegerValueField(.scrollWheelEventScrollPhase, value: 0)
                e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
            } else {
                // Gesture phases (1=began, 2=changed, 4=ended). With the
                // ended phase, AppKit adds a little inertia after lift;
                // "nophase" stops exactly 1:1.
                e.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
                e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 0)
            }
        }
    }
    if phase == 4 { scrollCarryY = 0; scrollCarryX = 0 }
    e.post(tap: .cghidEventTap)
}

// ---- scroll momentum (stage M): synthesize the trackpad-style decaying
// glide after a one-finger scroll lifts ----
// Only the "continuous" scroll variant gets momentum; "classic"/"nophase"
// and the two-finger pan are untouched. Momentum events carry pixel
// deltas, IsContinuous=1, ScrollPhase=0 and MomentumPhase=1/2/4, posted
// from a main-run-loop Timer (same serialization point as the other
// posts, which all happen on this loop or on dedicated serial queues),
// so they never interleave with another post mid-event.
let MOMENTUM_MIN_SPEED = 60.0     // pt/s; below this no momentum begins
let MOMENTUM_END_SPEED = 8.0      // pt/s; below this the glide ends
let MOMENTUM_TICK = 0.016         // ~16ms between synthesized events
let MOMENTUM_WINDOW = 0.12        // speed samples kept (100-150ms band)

final class ScrollMomentum {
    var active = false
    var vx: Double = 0            // pt/s (same sign convention as posted dy/dx)
    var vy: Double = 0
    var lastTick: Double = 0
    var point: CGPoint = .zero
    var timer: Timer? = nil
    var first = true
}
let momentum = ScrollMomentum()

func momentumCancel() {
    guard momentum.active else { return }
    momentum.timer?.invalidate()
    momentum.timer = nil
    momentum.active = false
    // Best effort: close the receiver's momentum gesture with a zero
    // delta, MomentumPhase=4 final event.
    postScroll(dy: 0, dx: 0, at: momentum.point, momentumPhase: 4)
    logLine("MOMENTUM end reason=cancelled")
}

func momentumBegin(vx: Double, vy: Double, at p: CGPoint) {
    guard scrollMomentumOn, scrollVariant == "continuous" else { return }
    guard hypot(vx, vy) >= MOMENTUM_MIN_SPEED else { return }
    // Defensive: never run two momentum loops at once.
    if momentum.active { momentumCancel() }
    momentum.active = true
    momentum.vx = vx
    momentum.vy = vy
    momentum.point = p
    momentum.first = true
    momentum.lastTick = now()
    logLine(String(format: "MOMENTUM begin vx=%.1f vy=%.1f", vx, vy))
    momentum.timer = Timer.scheduledTimer(withTimeInterval: MOMENTUM_TICK, repeats: true) { _ in momentumTick() }
}

func momentumTick() {
    guard momentum.active else { return }
    let t = now()
    var dt = t - momentum.lastTick
    momentum.lastTick = t
    if !(dt > 0) || dt > 0.1 { dt = MOMENTUM_TICK }   // clock glitch / long stall: use the nominal tick
    // Exponential decay; delta = current (decayed) velocity x dt.
    let decay = exp(-dt / momentumTau)
    momentum.vx *= decay
    momentum.vy *= decay
    if hypot(momentum.vx, momentum.vy) < MOMENTUM_END_SPEED {
        momentum.timer?.invalidate()
        momentum.timer = nil
        momentum.active = false
        postScroll(dy: 0, dx: 0, at: momentum.point, momentumPhase: 4)
        logLine("MOMENTUM end reason=decayed")
        return
    }
    let dy = momentum.vy * dt
    let dx = momentum.vx * dt
    let phase: Int64 = momentum.first ? 1 : 2
    momentum.first = false
    postScroll(dy: dy, dx: dx, at: momentum.point, momentumPhase: phase)
}

// Stage D1: every synthetic hotkey that presses Control/Fn runs on this
// one serial queue, so two hotkeys can never interleave their modifier
// down/up sequences (which would leave a modifier stuck).
let keyPostQueue = DispatchQueue(label: "TouchBridge.keyPost")

// Dock reveal via the "Move focus to the Dock" keyboard shortcut (Ctrl+F3,
// symbolic hotkey ID 8, verified enabled on this machine). Route change
// suggested by Claude (2026-10-29) after 6 synthetic-pointer attempts
// (glide/park variants) never summoned the Dock.
// Round 2 result: the Dock DID appear, but on the wrong display (DELL
// portrait) instead of the touched JAPANNEXT. Round 3: warp the system
// cursor to the swipe point first (authoritative position, no events),
// let it settle, then send the key — the Dock's display choice hopefully
// follows the cursor's display.
func postDockFocusKey(at p: CGPoint) {
    keyPostQueue.async {
        CGWarpMouseCursorPosition(p)
        CGAssociateMouseAndMouseCursorPosition(1)
        lastPostedPos = p
        Thread.sleep(forTimeInterval: 0.08)
        // The stored symbolic-hotkey modifiers for Ctrl+F3 are 0x840000,
        // which include the secondary-Fn bit (0x800000). A plain Ctrl-only
        // synthetic event did not match in round 1; include .maskSecondaryFn.
        // Modifiers go as EXPLICIT key events (59=Control, 63=Fn) so the
        // virtual modifier state rises and falls symmetrically; flag-only
        // annotations risk leaving Control stuck for later events.
        func key(_ code: CGKeyCode, _ down: Bool, _ flags: CGEventFlags) {
            if let e = CGEvent(keyboardEventSource: evSrc, virtualKey: code, keyDown: down) {
                e.flags = flags
                e.post(tap: .cghidEventTap)
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        let both: CGEventFlags = [.maskControl, .maskSecondaryFn]
        key(59, true, [.maskControl])        // Control down
        key(63, true, both)                  // Fn down
        key(99, true, both)                  // F3 down
        key(99, false, both)                 // F3 up
        key(63, false, [.maskControl])       // Fn up
        key(59, false, [])                   // Control up
        logLine("HOTKEY Fn+Ctrl+F3 sent (explicit modifiers)")
    }
}

// Stage D1: 3-finger swipe -> the symbolic hotkey stored in
// com.apple.symbolichotkeys. Stage E: the same recipe also sends the
// pinch-out "Show Desktop" hotkey (ID 36), so the sequence itself lives in
// postHotkeyAction below and this is a thin wrapper that keeps the
// stage D1 log wording ("ACTION swipe3 up -> MissionControl ...").
func postSwipe3Hotkey(direction: String, name: String, keycode: Int, flags: UInt64, at p: CGPoint?) {
    postHotkeyAction("swipe3 \(direction) -> \(name)",
                     keycode: keycode, flags: flags, at: p)
}

// Warps the cursor to the touch point, presses Control (59) and Fn (63) as
// EXPLICIT key events, posts the key with the stored modifier flags, then
// raises both modifiers again. The release lives in one function invoked
// from `defer`, so every path (including a failed CGEvent) leaves no
// modifier down; the release itself is what the "released" log line
// reports. `action` is the fixed "swipe3 up -> MissionControl" /
// "pinch4 out -> ShowDesktop R=.. t=.." part of the log line.
func postHotkeyAction(_ action: String, keycode: Int, flags: UInt64, at p: CGPoint?) {
    let mods = CGEventFlags(rawValue: flags)
    let wantCtrl = mods.contains(.maskControl)
    let wantFn = mods.contains(.maskSecondaryFn)
    keyPostQueue.async {
        if let p = p {
            CGWarpMouseCursorPosition(p)
            CGAssociateMouseAndMouseCursorPosition(1)
            lastPostedPos = p
            Thread.sleep(forTimeInterval: 0.05)
        }

        var ctrlDown = false
        var fnDown = false

        func sendKey(_ code: CGKeyCode, _ down: Bool, _ fl: CGEventFlags) -> Bool {
            var posted = false
            if let e = CGEvent(keyboardEventSource: evSrc, virtualKey: code, keyDown: down) {
                e.flags = fl
                e.post(tap: .cghidEventTap)
                posted = true
            }
            Thread.sleep(forTimeInterval: 0.02)
            return posted
        }

        // Sole release point. Never call this directly; `defer` below
        // guarantees it runs after every exit from this closure. Both
        // modifiers are raised unconditionally (a key-up for a key that
        // never went down is harmless), so no synthetic modifier can
        // survive this sequence even if a down event failed.
        func releaseModifiers() {
            let hadCtrl = ctrlDown
            let hadFn = fnDown
            _ = sendKey(63, false, wantCtrl ? [.maskControl] : [])   // Fn up
            fnDown = false
            _ = sendKey(59, false, [])                               // Control up
            ctrlDown = false
            let residual = CGEventSource.flagsState(.combinedSessionState).rawValue
            swipe3ActionLog("ACTION \(action) key=\(keycode) mods=0x\(String(flags, radix: 16)) released ctrlDown=\(hadCtrl ? 1 : 0) fnDown=\(hadFn ? 1 : 0) residual=0x\(String(residual, radix: 16))")
        }
        defer { releaseModifiers() }

        if wantCtrl {
            ctrlDown = sendKey(59, true, [.maskControl])
            if !ctrlDown {
                swipe3ActionLog("ACTION \(action) aborted (Control down failed)")
                return
            }
        }
        if wantFn {
            fnDown = sendKey(63, true, wantCtrl ? [.maskControl, .maskSecondaryFn] : [.maskSecondaryFn])
            if !fnDown {
                swipe3ActionLog("ACTION \(action) aborted (Fn down failed)")
                return
            }
        }
        _ = sendKey(CGKeyCode(keycode), true, mods)
        _ = sendKey(CGKeyCode(keycode), false, mods)
    }
}

// Stage F: the two edge actions. `kind` is "right" (notification center)
// or "corner" (control center); the log/action string is built from it so
// the postHotkeyAction "released" line continues the same ACTION prefix.
// ID 163 (F10, Fn) is read from com.apple.symbolichotkeys at launch; the
// control-center shortcut has no symbolic-hotkey ID on this Mac, so its
// fixed Fn+C values (keycode 8, secondary-Fn 0x800000) are used.
func fireEdgeAction(_ kind: String, at p: CGPoint) {
    guard edgeActionsOn else { return }
    let name = kind == "right" ? "NotificationCenter" : "ControlCenter"
    let keycode: Int
    let flags: UInt64
    if kind == "right" {
        guard let hk = swipe3Hotkeys[163], hk.enabled else {
            logLine("ACTION edge-right -> NotificationCenter skipped (hotkey id=163 disabled or unreadable)")
            return
        }
        keycode = hk.keycode
        flags = hk.flags
    } else {
        keycode = 8
        flags = 0x800000
    }
    let since = now() - edgeActionLastT
    if since < EDGE_ACTION_COOLDOWN {
        logLine("ACTION edge-\(kind) -> \(name) skipped cooldown sinceMs=\(Int((since * 1000).rounded()))")
        return
    }
    edgeActionLastT = now()
    postHotkeyAction("edge-\(kind) -> \(name)", keycode: keycode, flags: flags, at: p)
}

// Esc: drops the Dock's keyboard focus (dismisses a summoned Dock).
func postEscapeKey() {
    let esc: CGKeyCode = 53
    if let down = CGEvent(keyboardEventSource: evSrc, virtualKey: esc, keyDown: true) {
        down.post(tap: .cghidEventTap)
    }
    if let up = CGEvent(keyboardEventSource: evSrc, virtualKey: esc, keyDown: false) {
        up.post(tap: .cghidEventTap)
    }
}

// Bounds of the currently open context menu window (layer 101), if any.
// Window bounds are readable without extra permissions (titles are not).
func findMenuBounds(near: CGPoint) -> CGRect? {
    guard let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else { return nil }
    var best: CGRect? = nil
    var bestArea: Double = -1
    for w in list {
        guard let layer = w[kCGWindowLayer as String] as? Int, layer == 101,
              let bd = w[kCGWindowBounds as String] as? NSDictionary else { continue }
        var r = CGRect.zero
        if !CGRectMakeWithDictionaryRepresentation(bd as CFDictionary, &r) { continue }
        let area = Double(r.width * r.height)
        if r.contains(near) { return r }
        if area > bestArea { bestArea = area; best = r }
    }
    return best
}

// Edge reveal for the menu bar: glide smoothly to the edge and park, then
// post nothing more (frozen recipe, see notes/phase2_test_results_20261029.md).
func pushToEdge(dock: Bool, x: Double, rect: CGRect) {
    DispatchQueue.global().async {
        let ys: [Double]
        if dock {
            ys = [rect.maxY - 40, rect.maxY - 20, rect.maxY - 8, rect.maxY - 1, rect.maxY - 1]
        } else {
            ys = [rect.minY + 40, rect.minY + 20, rect.minY + 8, rect.minY, rect.minY - 10]
        }
        for y in ys {
            postMouse(.mouseMoved, CGPoint(x: x, y: y))
            Thread.sleep(forTimeInterval: 0.05)
        }
        // The auto-hidden menu bar only slides in (and stays) when the pointer keeps
        // reporting at the top edge: the 5-step push alone left it hidden for 3 s
        // (tests/menubar_reveal_probe.swift, 2026-10-31). Keep nudging along the edge
        // for ~0.5 s, as the old finger-follow code did.
        if !dock {
            for i in 0..<20 {
                postMouse(.mouseMoved, CGPoint(x: x + Double(i % 2), y: rect.minY))
                Thread.sleep(forTimeInterval: 0.025)
            }
        }
    }
}

// ---- gesture state machine (unchanged from CLI prototype) ----
enum GState { case idle, pending, scrolling, dragging, consumed, edgeDock, edgeMenu }

final class Bridge {
    let rect: CGRect
    let displayID: CGDirectDisplayID
    var state: GState = .idle
    var edgeOut = false
    var dockGrabbed = false
    var grabPoint = CGPoint.zero
    var dockOpenTime: Double = 0
    var dockTapTime: Double = 0
    var dockTapPoint = CGPoint.zero
    var lastMoveStamp: Double = 0
    var menuDismissPending = false
    var menuDismissTime = 0.0
    var menuBounds: CGRect? = nil
    var menuDivergePolls = 0
    var cursorHidden = false
    var startPoint = CGPoint.zero
    var lastPoint = CGPoint.zero
    var startTime = 0.0
    var titleBarStart = false
    // Stage F: start-position zone for the one-finger edge actions. Fixed
    // at contact start so the corner always wins over the top/right edges.
    var startInCorner = false
    var menuBarVisibleAtStart = true
    var startInRightEdge = false
    var doubleTapCandidate = false
    var dragArmed = false
    var dtapHoldDrag = false
    var holdArmDrag = false
    // Stage H: window-border snap for this contact (nil = none) and the
    // offset added to every drag/up point so the drag runs from the snapped press.
    var resizeSnap: ResizeSnap? = nil
    var dragOffset = CGPoint.zero
    var lastTapTime = -10.0
    var lastTapPoint = CGPoint.zero
    var lastRaw: (Bool, Int, Int)? = nil
    var scrollEvents = 0
    var scrollSumDy = 0.0
    // Stage M: speed samples from the last MOMENTUM_WINDOW seconds of
    // this scroll session, used to seed the momentum glide at lift.
    // (Session-wide averages are not used; the pre-lift velocity is
    // what the glide needs.)
    var scrollSamples: [(t: Double, dy: Double, dx: Double)] = []
    var scrollVelY = 0.0
    var scrollVelX = 0.0
    // Stage D1 exclusivity: once the gesture recorder has accepted a 2nd
    // finger for the session, the single-finger path must send nothing
    // more for the rest of this touch sequence (no scroll, drag, click).
    var suppressSingleFinger = false

    init(rect: CGRect, displayID: CGDirectDisplayID) {
        self.rect = rect
        self.displayID = displayID
    }

    func hideCursor() {
        if !cursorHidden {
            configureCursorInBackground()
            // Per-display hide with SetsCursorInBackground (rc=0) still left
            // the cursor visible (2026-10-29 test), so hide on ALL active
            // displays in this round.
            var count: UInt32 = 0
            CGGetActiveDisplayList(0, nil, &count)
            var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
            CGGetActiveDisplayList(count, &ids, &count)
            for id in ids { CGDisplayHideCursor(id) }
            cursorHidden = true
            logLine("CURSOR hide requested (all displays, SetsCursorInBackground)")
        }
    }
    func showCursor() {
        if cursorHidden {
            var count: UInt32 = 0
            CGGetActiveDisplayList(0, nil, &count)
            var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
            CGGetActiveDisplayList(count, &ids, &count)
            for id in ids { CGDisplayShowCursor(id) }
            cursorHidden = false
            logLine("CURSOR show")
        }
    }
    func pollCursor() {
        guard state == .idle else { return }
        guard let ev = CGEvent(source: nil) else { return }
        let loc = ev.location
        let diverged = hypot(loc.x - lastPostedPos.x, loc.y - lastPostedPos.y) > 2
        if menuDismissPending {
            if diverged {
                menuDivergePolls += 1
                if menuDivergePolls >= 2 {
                    // Sustained divergence = he really moved the mouse and
                    // dismissed the menu himself; no Esc needed. (A single
                    // diverged poll can be a false positive from our own
                    // warps/posts, so require two in a row.)
                    menuDismissPending = false
                    menuBounds = nil
                    menuDivergePolls = 0
                    logLine("menu-dismiss cancelled (physical mouse moved)")
                }
            } else {
                menuDivergePolls = 0
            }
        }
        if cursorHidden && diverged {
            showCursor()
            logLine("CURSOR show (physical mouse moved)")
        }
    }

    func toGlobal(x: Int, y: Int) -> CGPoint {
        let u = Double(x) / DEV_MAX_X
        let v = Double(y) / DEV_MAX_Y
        return CGPoint(x: rect.origin.x + u * rect.width,
                       y: rect.origin.y + v * rect.height)
    }

    func resetScrollSamples() {
        scrollSamples.removeAll(keepingCapacity: true)
        scrollVelX = 0
        scrollVelY = 0
    }

    // Record one posted scroll delta and refresh the windowed velocity.
    // Velocity = summed deltas over the window / (newest - oldest
    // sample time); needs >= 2 samples and a non-trivial span. When
    // the window is too thin the last known velocity is kept.
    func noteScrollSample(dy: Double, dx: Double) {
        let t = now()
        scrollSamples.append((t: t, dy: dy, dx: dx))
        let cutoff = t - MOMENTUM_WINDOW
        if scrollSamples.count > 64 { scrollSamples.removeFirst(scrollSamples.count - 64) }
        scrollSamples.removeAll { $0.t < cutoff }
        guard scrollSamples.count >= 2 else { return }
        let first = scrollSamples.first!
        let last = scrollSamples.last!
        let span = last.t - first.t
        guard span > 0.005 else { return }
        var sy = 0.0, sx = 0.0
        for s in scrollSamples { sy += s.dy; sx += s.dx }
        scrollVelY = sy / span
        scrollVelX = sx / span
    }

    func handle(contact: Bool, x: Int, y: Int) {
        // Stage M: any new finger (fresh contact report) cuts a running
        // momentum glide, even before it becomes a pair gesture. Done
        // before the dedupe so a re-reported identical coordinate pair
        // cannot keep the glide alive either.
        if contact { momentumCancel() }
        if let l = lastRaw, l.0 == contact && l.1 == x && l.2 == y { return }
        lastRaw = (contact, x, y)
        // A multi-finger gesture owns this sequence from the moment its
        // 2nd finger was accepted: swallow everything (move, and crucially
        // the lift, which would otherwise post a tap click at the end of
        // a 3-finger swipe).
        if suppressSingleFinger { return }
        let p = toGlobal(x: x, y: y)
        if contact {
            if state == .idle { beginContact(p) } else { moveContact(p) }
        } else {
            if state != .idle { endContact(p) }
        }
    }

    func dockIsOpen() -> Bool { dockOpenTime > 0 && now() - dockOpenTime < 25 }

    func beginContact(_ p: CGPoint) {
        if menuDismissPending {
            // A context menu opened by our synthetic right-click may still
            // be up. Decide by WHERE this contact lands (bounds captured
            // after the right-click; a plain Esc-first design would make
            // the menu unusable, as the user pointed out):
            // - inside the menu: pass through untouched (item selection)
            // - outside: Esc to dismiss and swallow this contact, exactly
            //   like a real mouse click outside a menu
            // - bounds unknown: pass through (old behavior)
            let bounds = menuBounds
            menuDismissPending = false
            menuBounds = nil
            if let b = bounds, now() - menuDismissTime < 30 {
                if b.contains(p) {
                    logLine("menu contact inside menu bounds: pass through")
                } else {
                    postEscapeKey()
                    state = .consumed
                    logLine("ACTION menu-dismiss esc + swallow contact")
                    return
                }
            }
        }
        scrollEvents = 0
        scrollSumDy = 0
        startPoint = p
        lastPoint = p
        startTime = now()
        lastMoveStamp = startTime
        dockGrabbed = false
        dragArmed = false
        dtapHoldDrag = false
        holdArmDrag = false
        edgeOut = false
        dragOffset = .zero
        resizeSnap = findResizeSnap(at: p, display: rect)
        titleBarStart = isTitleBarPoint(p)
        menuBarVisibleAtStart = menuBarIsVisible(displayID: displayID)
        let lx0 = p.x - rect.origin.x
        let ly0 = p.y - rect.origin.y
        startInCorner = lx0 > rect.width - EDGE_CORNER_W && ly0 < EDGE_BAND
        startInRightEdge = lx0 > rect.width - EDGE_BAND
        doubleTapCandidate = (startTime - lastTapTime) < DTAP_WINDOW
            && hypot(p.x - lastTapPoint.x, p.y - lastTapPoint.y) < DTAP_DIST
        state = .pending
        hideCursor()
        // Stage H: hover the border from the start so the window server has
        // already seen the pointer there when the press comes.
        postMouse(.mouseMoved, resizeSnap?.point ?? p)
        logLine("CONTACT start at (\(Int(p.x)),\(Int(p.y))) titlebar=\(titleBarStart) dtap=\(doubleTapCandidate)")
        if let sn = resizeSnap {
            logLine("RESIZE-SNAP candidate kind=\(sn.kind) screenEdge=\(sn.atScreenEdge) window=\(sn.owner) from=(\(Int(p.x)),\(Int(p.y))) to=(\(Int(sn.point.x)),\(Int(sn.point.y)))")
        }
    }

    func moveContact(_ p: CGPoint) {
        let dxTot = p.x - startPoint.x
        let dyTot = p.y - startPoint.y
        let dist = hypot(dxTot, dyTot)
        switch state {
        case .pending:
            // Hold-drag (stage B): armed by a still hold (see tick).
            // Moving past MOVE_THRESH starts a normal drag before
            // any scroll classification. A slow scroll that pauses
            // less than HOLD_ARM_SEC never arms, so it cannot be
            // misclassified -- that is the point of the 0.50 s value.
            if dragArmed && dist > MOVE_THRESH {
                holdArmDrag = true
                state = .dragging
                if let sn = resizeSnap {
                    dragOffset = CGPoint(x: sn.point.x - startPoint.x, y: sn.point.y - startPoint.y)
                    postMouse(.leftMouseDown, sn.point)
                    postMouse(.leftMouseDragged, CGPoint(x: p.x + dragOffset.x, y: p.y + dragOffset.y))
                    logLine("RESIZE-SNAP begin kind=\(sn.kind) mode=hold window=\(sn.owner) from=(\(Int(startPoint.x)),\(Int(startPoint.y))) to=(\(Int(sn.point.x)),\(Int(sn.point.y)))")
                } else {
                    postMouse(.leftMouseDown, startPoint)
                    postMouse(.leftMouseDragged, p)
                }
                logLine("ACTION drag-begin (hold) at (\(Int(startPoint.x)),\(Int(startPoint.y)))")
                lastPoint = p
                return
            }
            // Stage H quick grab: a window border that is NOT on the display edge
            // can be grabbed without a hold when the first movement runs across it.
            // Checked before the edge actions so a window near the display edge is
            // still resizable; a border ON the display edge needs the hold above.
            if let sn = resizeSnap, !sn.atScreenEdge, dist > EDGE_DECIDE,
               resizeSnapQuickDirectionOK(sn.kind, dx: dxTot, dy: dyTot) {
                state = .dragging
                dragOffset = CGPoint(x: sn.point.x - startPoint.x, y: sn.point.y - startPoint.y)
                postMouse(.leftMouseDown, sn.point)
                postMouse(.leftMouseDragged, CGPoint(x: p.x + dragOffset.x, y: p.y + dragOffset.y))
                logLine("RESIZE-SNAP begin kind=\(sn.kind) mode=quick window=\(sn.owner) from=(\(Int(startPoint.x)),\(Int(startPoint.y))) to=(\(Int(sn.point.x)),\(Int(sn.point.y)))")
                lastPoint = p
                return
            }
            // Stage F: edge actions decided while still pending. The zone
            // was fixed at contact start; a corner start only follows the
            // corner path, so it takes priority over the top edge (menu)
            // and the right edge (notification center) below.
            //   corner: down or left, 16pt
            //   right:  left-dominant (|dx| > 1.5|dy|), 16pt
            // On confirm the contact is consumed: moveContact/endContact do
            // nothing more, so no scroll or click is posted.
            if edgeActionsOn && dist > EDGE_DECIDE {
                if startInCorner {
                    if dyTot > 0 || dxTot < 0 {
                        fireEdgeAction("corner", at: p)
                        state = .consumed
                        lastPoint = p
                        return
                    }
                } else if startInRightEdge && dxTot < 0 && abs(dxTot) > 1.5 * abs(dyTot) {
                    fireEdgeAction("right", at: p)
                    state = .consumed
                    lastPoint = p
                    return
                }
            }
            // Early edge arming: a contact that STARTS in an edge band
            // commits to the drawer after a short (16pt) inward move, so
            // a light flick summons the Dock / menu bar. Before this, the
            // generic 42pt decide distance applied to edges too, and only
            // a careful, deliberate swipe worked (user report 2026-10-30).
            let localY = startPoint.y - rect.origin.y
            let verticalDominant = abs(dyTot) > 1.5 * abs(dxTot)
            if dist > EDGE_DECIDE && verticalDominant {
                if localY > rect.height - EDGE_BAND && dyTot < 0 {
                    postDockFocusKey(at: p)
                    dockOpenTime = now()
                    state = .edgeDock
                    logLine("ACTION edge-dock begin (drawer) at x=\(Int(p.x))")
                    lastPoint = p
                    return
                }
                if localY < ((titleBarStart && menuBarVisibleAtStart) ? EDGE_MENU_TITLE_BAND : EDGE_BAND) && dyTot > 0 {
                    pushToEdge(dock: false, x: p.x, rect: rect)
                    state = .edgeMenu
                    logLine("ACTION edge-menu begin (drawer) at x=\(Int(p.x))")
                    lastPoint = p
                    return
                }
            }
            if dist > DECIDE_DIST {
                if titleBarStart {
                    state = .dragging
                    postMouse(.leftMouseDown, startPoint)
                    postMouse(.leftMouseDragged, p)
                    logLine("ACTION drag-begin (titlebar) at (\(Int(startPoint.x)),\(Int(startPoint.y)))")
                } else {
                    state = .scrolling
                    let dy = (p.y - startPoint.y) * SCROLL_SCALE
                    let dx = (p.x - startPoint.x) * SCROLL_SCALE
                    resetScrollSamples()
                    // The phase-1 event carries the movement accumulated while
                    // pending; it is not a timing sample for the pre-lift
                    // velocity, so it is not fed into the window.
                    postScroll(dy: dy, dx: dx, at: p, phase: 1)
                    scrollEvents += 1
                    scrollSumDy += dy
                    logLine("ACTION scroll-begin dy=\(Int(dy))")
                }
            }
        case .scrolling:
            let dy = (p.y - lastPoint.y) * SCROLL_SCALE
            let dx = (p.x - lastPoint.x) * SCROLL_SCALE
            if dy != 0 || dx != 0 {
                postScroll(dy: dy, dx: dx, at: p)
                scrollEvents += 1
                scrollSumDy += dy
                noteScrollSample(dy: dy, dx: dx)
            }
        case .dragging:
            postMouse(.leftMouseDragged, CGPoint(x: p.x + dragOffset.x, y: p.y + dragOffset.y))
        case .edgeDock:
            // Hover follows the finger: Dock magnification sweeps naturally.
            // A pause (0.28s, see tick) grabs the icon under the finger;
            // from then on the contact drags it (reorder / drag out).
            if hypot(p.x - lastPoint.x, p.y - lastPoint.y) > 2 { lastMoveStamp = now() }
            edgeOut = (p.y - rect.origin.y) > rect.height - EDGE_OUT_BAND
            postMouse(dockGrabbed ? .leftMouseDragged : .mouseMoved, p)
        case .edgeMenu:
            // The swipe only reveals the menu bar (pushToEdge parked the pointer at
            // the top edge once); the pointer no longer follows the finger. Only the
            // slide-back-out dismissal is tracked.
            edgeOut = (p.y - rect.origin.y) < EDGE_OUT_BAND
        default:
            break
        }
        lastPoint = p
    }

    func endContact(_ p: CGPoint) {
        if doubleTapCandidate {
            let pressMs = Int((now() - startTime) * 1000)
            let movedPt = Int(hypot(lastPoint.x - startPoint.x, lastPoint.y - startPoint.y))
            let result: String
            switch state {
            case .pending: result = "tap"
            case .dragging: result = dtapHoldDrag ? "hold-drag" : (holdArmDrag ? "armed-drag" : "other")
            case .scrolling: result = "scroll"
            default: result = "other"
            }
            logLine("DTAP2 pressMs=\(pressMs) moved=\(movedPt) result=\(result)")
        }
        switch state {
        case .pending:
            let inStrip = (p.y - rect.origin.y) > rect.height - DOCK_STRIP
            if dockIsOpen() && inStrip {
                // Selection model on the open Dock (user's choice,
                // 2026-10-30): single tap = hover/select only (swallowed),
                // double tap = launch. Prevents accidental launches while
                // aiming via magnification.
                if now() - dockTapTime < DTAP_WINDOW && hypot(p.x - dockTapPoint.x, p.y - dockTapPoint.y) < 48 {
                    dockTapTime = 0
                    dockOpenTime = 0
                    postMouse(.leftMouseDown, p)
                    postMouse(.leftMouseUp, p)
                    lastTapTime = now()
                    lastTapPoint = p
                    logLine("ACTION dock double-tap -> launch at (\(Int(p.x)),\(Int(p.y)))")
                } else {
                    dockTapTime = now()
                    dockTapPoint = p
                    logLine("ACTION dock tap #1 (hover only) at (\(Int(p.x)),\(Int(p.y)))")
                }
            } else {
                if dockIsOpen() { dockOpenTime = 0 }
                // Stage I: move the tap onto a nearby small control (nil = leave it).
                let tp = tapSnapTarget(for: p, display: rect) ?? p
                postMouse(.leftMouseDown, tp)
                postMouse(.leftMouseUp, tp)
                lastTapTime = now()
                lastTapPoint = p   // raw point: double-tap candidacy compares raw finger points
                logLine("ACTION tap at (\(Int(tp.x)),\(Int(tp.y)))")
            }
        case .dragging:
            postMouse(.leftMouseUp, CGPoint(x: p.x + dragOffset.x, y: p.y + dragOffset.y))
            logLine("ACTION drag-end at (\(Int(p.x)),\(Int(p.y)))")
            if resizeSnap != nil && dragOffset != .zero { logLine("RESIZE-SNAP end") }
            dragOffset = .zero
        case .scrolling:
            postScroll(dy: 0, dx: 0, at: p, phase: 4)
            logLine("ACTION scroll-end")
            logLine("SCROLLSTATS events=\(scrollEvents) sumDy=\(Int(scrollSumDy))")
            // Stage M: finger lifted -- hand off the pre-lift velocity to
            // the synthesized momentum glide (no-op unless it exceeds the
            // threshold and momentum is enabled).
            momentumBegin(vx: scrollVelX, vy: scrollVelY, at: p)
            resetScrollSamples()
        case .edgeDock:
            if dockGrabbed {
                // Grab is drag-only now (launch is double-tap): if the
                // finger barely moved, cancel the click by releasing the
                // button ABOVE the strip instead of on the icon.
                let moved = hypot(p.x - grabPoint.x, p.y - grabPoint.y)
                if moved < 8 {
                    let cancelPoint = CGPoint(x: p.x, y: rect.maxY - DOCK_STRIP - 24)
                    postMouse(.leftMouseUp, cancelPoint)
                    logLine("ACTION edge-dock grab release (click cancelled)")
                } else {
                    postMouse(.leftMouseUp, p)
                    logLine("ACTION edge-dock drop at (\(Int(p.x)),\(Int(p.y)))")
                }
                dockGrabbed = false
                dockOpenTime = now()
                break
            }
            if edgeOut {
                postEscapeKey()
                dockOpenTime = 0
                logLine("ACTION edge-dock dismiss (slid out)")
            } else {
                dockOpenTime = now()
                logLine("ACTION edge-dock release (hover only, no launch)")
            }
        case .edgeMenu:
            if edgeOut {
                let away = CGPoint(x: p.x, y: rect.minY + 140)
                CGWarpMouseCursorPosition(away)
                lastPostedPos = away
                logLine("ACTION edge-menu dismiss (slid out)")
            } else {
                // The swipe only reveals the menu bar (HIG); opening an item is
                // a later tap. The pointer stays glued to the top edge, so the
                // bar remains visible. (Releasing used to click the title under
                // the finger, which opened menu items after a slow swipe.)
                logLine("ACTION edge-menu release (reveal only, no open) at x=\(Int(p.x))")
            }
        default:
            break
        }
        dragArmed = false
        state = .idle
        // A normal single-finger release ends the hidden-cursor interval.
        // If another contact remains, allUp() restores it after the final
        // contact instead.
        if contacts.isEmpty { showCursor() }
    }

    func tick() {
        if state == .edgeDock {
            // Pause over an icon = grab it, so the rest of the contact
            // drags the icon instead of just hovering (Dock rearranging
            // was impossible before: the drawer never pressed down).
            if !dockGrabbed && now() - lastMoveStamp > 0.28 {
                let localY = lastPoint.y - rect.origin.y
                if localY > rect.height - DOCK_STRIP {
                    dockGrabbed = true
                    grabPoint = lastPoint
                    postMouse(.leftMouseDown, lastPoint)
                    logLine("ACTION edge-dock grab (pause) at (\(Int(lastPoint.x)),\(Int(lastPoint.y)))")
                }
            }
            return
        }
        guard state == .pending else { return }
        let held = now() - startTime
        let moved = hypot(lastPoint.x - startPoint.x, lastPoint.y - startPoint.y)
        if dtapHoldEnabled && doubleTapCandidate && held > DTAP_HOLD_SEC && moved <= MOVE_THRESH {
            dtapHoldDrag = true
            state = .dragging
            postMouse(.leftMouseDown, startPoint)
            logLine("ACTION drag-begin (double-tap hold) at (\(Int(startPoint.x)),\(Int(startPoint.y)))")
            return
        }
        if !dragArmed && held >= HOLD_ARM_SEC && moved <= MOVE_THRESH && (!titleBarStart || resizeSnap != nil) {
            let ly = startPoint.y - rect.origin.y
            let lx = startPoint.x - rect.origin.x
            let edgeStart = ly < EDGE_BAND || ly > rect.height - EDGE_BAND || lx > rect.width - EDGE_BAND
            let dockStrip = dockIsOpen() && ly > rect.height - DOCK_STRIP
            // Stage H: a window-border snap lifts the edge-band ban (resizing a
            // maximized window); a short flick without the hold stays an edge gesture.
            if (!edgeStart || resizeSnap != nil) && !dockStrip {
                dragArmed = true
                logLine("ACTION drag-armed at (\(Int(startPoint.x)),\(Int(startPoint.y))) heldMs=\(Int(held * 1000))")
            }
        }
        if held > LONGPRESS_SEC && moved <= MOVE_THRESH {
            dragArmed = false
            state = .consumed
            let sp = startPoint
            // Post down/up with a short dwell: an instantaneous pair left
            // context menus stuck open (they re-appeared at later tap
            // points) in the 2026-10-29 test; a real right-click has a
            // natural dwell, so mirror it.
            DispatchQueue.global().async {
                postMouse(.rightMouseDown, sp, button: .right)
                Thread.sleep(forTimeInterval: 0.06)
                postMouse(.rightMouseUp, sp, button: .right)
                Thread.sleep(forTimeInterval: 0.15)
                self.menuBounds = findMenuBounds(near: sp)
                logLine("menu bounds captured: \(String(describing: self.menuBounds))")
            }
            menuDismissPending = true
            menuDismissTime = now()
            logLine("ACTION right-click (long press) at (\(Int(startPoint.x)),\(Int(startPoint.y)))")
        }
    }

    func cancelContact() {
        // A second finger (or a palm intrusion) taking over also cuts any
        // running momentum glide: it is a "new contact" for stage M.
        momentumCancel()
        // End the current contact WITHOUT firing its action (a second
        // finger is turning this touch into a multi-finger gesture).
        if state == .dragging { postMouse(.leftMouseUp, CGPoint(x: lastPoint.x + dragOffset.x, y: lastPoint.y + dragOffset.y)); dragOffset = .zero }
        if state == .scrolling { postScroll(dy: 0, dx: 0, at: lastPoint, phase: 4) }
        dragArmed = false
        state = .idle
        lastRaw = nil
    }

    // Stage D1 exclusivity. Called when the gesture recorder accepts the
    // 2nd finger of a session. Two leak paths are closed here:
    //   1. the primary was already scrolling/dragging (its 2nd finger was
    //      too close for the tracker's PAIR_MIN_DIST, so the tracker never
    //      called cancelContact): finish that action cleanly now;
    //   2. the primary was still pending: swallow its later scroll/drag
    //      decision AND its release click (see handle() above).
    // A sensible scroll-end / mouse-up is posted so the receiver is not
    // left mid-gesture; the "up" cannot be un-sent, only not repeated.
    func suppressSingleFingerForMulti(reason: String) {
        momentumCancel()
        if suppressSingleFinger { return }
        suppressSingleFinger = true
        switch state {
        case .scrolling:
            postScroll(dy: 0, dx: 0, at: lastPoint, phase: 4)
            logLine("ACTION single-finger cut (scroll-end sent) prev=scrolling reason=\(reason)")
        case .dragging:
            postMouse(.leftMouseUp, lastPoint)
            logLine("ACTION single-finger cut (mouse-up sent) prev=dragging reason=\(reason)")
        case .pending:
            // The tracker normally cancels the primary when it forms a pair
            // (state already .idle); if it is still pending, this is the
            // path that would otherwise post a scroll/drag/later a click.
            logLine("ACTION single-finger suppressed prev=pending reason=\(reason)")
        default:
            // Already idle/consumed by the tracker's own pair handling:
            // nothing to cut and nothing to log.
            break
        }
        dragArmed = false
        dtapHoldDrag = false
        holdArmDrag = false
        state = .idle
        lastRaw = nil
    }

    func endSequence() {
        cancelContact()
        if cursorHidden { showCursor() }
    }

    func rightClickAt(rawX: Int, rawY: Int) {
        // Same posting recipe as the long-press right click (dwell +
        // menu-bounds capture), so the menu-dismiss logic applies.
        let sp = toGlobal(x: rawX, y: rawY)
        DispatchQueue.global().async {
            postMouse(.rightMouseDown, sp, button: .right)
            Thread.sleep(forTimeInterval: 0.06)
            postMouse(.rightMouseUp, sp, button: .right)
            Thread.sleep(forTimeInterval: 0.15)
            self.menuBounds = findMenuBounds(near: sp)
            logLine("menu bounds captured: \(String(describing: self.menuBounds))")
        }
        menuDismissPending = true
        menuDismissTime = now()
        logLine("ACTION right-click (two-finger tap) at (\(Int(sp.x)),\(Int(sp.y)))")
    }

    func forceUp() {
        if state == .dragging { postMouse(.leftMouseUp, CGPoint(x: lastPoint.x + dragOffset.x, y: lastPoint.y + dragOffset.y)); dragOffset = .zero }
        state = .idle
        showCursor()
    }
}

// ---- HID engine (start/stop around the manager) ----
var gBridge: Bridge? = nil

// MARK: - Digitizer (Report ID 1) multitouch tracker
// Frame layout (116 bytes). The descriptor gives X and Y a REPORT
// COUNT of 2 each, so every finger carries X twice and Y twice (the
// pairs hold identical values in practice; the first of each pair is
// used). First live frames (2026-10-30) proved this layout: with a
// 7-byte stride, Y was read out of X's duplicate field and taps
// landed in nonsense places.
//   byte 0: report id (1)
//   bytes 1 + i*11 (i = 0..<10): finger i -- tip/pad/contactID byte,
//     width, height, X (LE16 x2, 0...2624), Y (LE16 x2, 0...1856)
//   bytes 111..<115: scan time (LE32); byte 115: contact count
//
// Tracker (rewritten 2026-10-30 to Claude's spec,
// notes/request_pico_20261030_tracker.md): contacts are keyed by
// CONTACT ID (b0 >> 4), never by slot -- slots compact one frame
// after a lift and would silently swap the primary finger (the old
// active[0] bug). The primary finger drives the single-touch Bridge;
// a quick two-finger tap posts a right click through the Bridge.
// Ghost merging is gone (ghosts were an artifact of the 7-byte
// misread; a 24-raw merge could eat a real second finger in a
// pinch). The old scroll-freeze branch is replaced by the pair
// eligibility rules: a second finger only counts while the primary
// is still pending, so an established scroll/drag is never cancelled
// by a late touch.
let LIFT_GRACE = 0.040        // s without appearing in a frame -> lifted
let PALM_HEIGHT = 44          // Height >= this is not a finger (fingers <= 41 measured)
let OUTLIER_JUMP = 300        // raw; same-ID jump >= this in one frame is dropped
let REUSE_GUARD = 150         // raw; reappearance farther than this = new contact
let PAIR_WINDOW = 0.250       // s after the primary starts for a 2nd finger to count
let PAIR_MIN_DIST = 60.0      // raw between primary and 2nd finger
let PAIR_MIN_FRAMES = 3       // consecutive frames the 2nd finger must persist
let PAIR_MIN_PERSIST = 0.040  // s the 2nd finger must persist
let TAP2_MAX_SEC = 0.35       // two-finger tap: max duration
let TAP2_MAX_MOVE = 18.0      // two-finger tap: max centroid travel (raw)

func uptimeNow() -> Double { ProcessInfo.processInfo.systemUptime }

struct MTContact {
    let id: Int                  // b0 >> 4
    var startT: Double           // uptime seconds
    var startRaw: (Int, Int)
    var raw: (Int, Int)          // last accepted position
    var lastSeenT: Double
    var missingSinceT: Double? = nil
    var frames: Int = 0
    var height: Int
    var maxHeight: Int
    var width: Int
    var wRun: Int
    var w8Frames: Int
    var isPalm: Bool             // sticky once true
    var gen: Int = 0             // missing-generation for the grace re-check
}

enum MTPhase { case idle, one, two, consumed }

var contacts: [Int: MTContact] = [:]
var arrival: [Int] = []          // non-palm contact IDs in arrival order (N-finger ready)
var mtPhase: MTPhase = .idle
var primaryId: Int? = nil
var pairId: Int? = nil
var candidateId: Int? = nil
var candidateSinceT: Double = 0
var candidateBaseFrames = 0
var lateIds: Set<Int> = []
var lateContactIgnored = 0
var peakCount = 0
var twoStartT: Double = 0
var twoCentroid: (Double, Double) = (0, 0)
var twoMoved: Double = 0
var seqStartT: Double? = nil
var seqGapMax: Double = 0
var lastEndReason = ""
var lastPresentIds: Set<Int> = []
var palmRejectedTotal = 0
var palmMaxHTotal = 0
var palmLock = false
var arrivalTimes: [Double] = []
var recentUps: [(id: Int, t: Double, raw: (Int, Int))] = []
var trackerEpoch = 0
var dupIdCount = 0
var b0BitsWarned = false
var b0BitsCount = 0
var mtDebugFrames = 0

struct TraceFrame { var t: Int; var line: String }
var traceBuf: [TraceFrame] = []
var traceContactMark = 0
var traceAppendedTotal = 0
var traceContactMarkTotal = 0

func traceRecord(t: Int, rawN: Int, n: Int, scan: Int, slots: String, prim: String) {
    let line = "t=\(t) scan=\(scan) rawN=\(rawN) n=\(n) slots=[\(slots)] prim=\(prim) bridge=\(String(describing: gBridge?.state)) phase=\(mtPhase) cand=\(candidateId ?? -1)"
    traceBuf.append(TraceFrame(t: t, line: line))
    traceAppendedTotal += 1
    if traceBuf.count > 300 { traceBuf.removeFirst(traceBuf.count - 300) }
}

// Per-contact trace files (logs/mt_trace_*.log, one file per touch, ~4 KB each) are a
// debugging aid: 2246 of them (19 MB) piled up in one day. Only written with --mt-trace.
let mtTraceFilesOn = CommandLine.arguments.contains("--mt-trace")

func dumpTrace(reason: String) {
    guard mtTraceFilesOn else { return }
    guard let s = seqStartT else { return }
    let dur = Int((uptimeNow() - s) * 1000)
    let skippedTotal = traceAppendedTotal - traceBuf.count
    let sliceStart = max(0, traceContactMarkTotal - skippedTotal)
    let slice = Array(traceBuf.dropFirst(min(sliceStart, traceBuf.count)))
    var intervals: [Int] = []
    if slice.count > 1 { for i in 1..<slice.count { intervals.append(slice[i].t - slice[i - 1].t) } }
    let sorted = intervals.sorted()
    let med = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
    let p90 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.9))]
    let mx = sorted.last ?? 0
    var out = "TRACE reason=\(reason) durationMs=\(dur) frames=\(slice.count) lateIgnored=\(lateContactIgnored)\n"
    out += "intervals ms: median=\(med) p90=\(p90) max=\(mx)\n"
    for f in slice { out += f.line + "\n" }
    let dir = touchLogDir
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let name = "mt_trace_\(Int(Date().timeIntervalSince1970)).log"
    try? out.write(toFile: dir + "/" + name, atomically: true, encoding: .utf8)
    logLine("TRACE dumped \(name) reason=\(reason) durationMs=\(dur)")
}

func markLate(_ id: Int, now: Double) {
    if candidateId == id { candidateId = nil }
    if lateIds.contains(id) { return }
    lateIds.insert(id)
    lateContactIgnored += 1
    let after = primaryId.flatMap { contacts[$0] }.map { Int((now - $0.startT) * 1000) } ?? 0
    logLine("LATE ignored id=\(id) afterMs=\(after)")
}

func beginSequenceIfNeeded(now: Double) {
    if seqStartT != nil { return }
    seqStartT = now
    traceContactMark = max(0, traceBuf.count - 10)
    traceContactMarkTotal = max(0, traceAppendedTotal - 10)
    seqGapMax = 0
    peakCount = 0
    lateContactIgnored = 0
    lastEndReason = ""
}

func allUp(now: Double) {
    // Stage D1: the gesture recorder now also runs when swipe3 actions are
    // on (not only in --mt-log-gestures), so it must be told the touch
    // sequence ended in either mode.
    if gestureEngineActive { gestureSessionEnd(now: now) }
    if palmRejectedTotal > 0 {
        logLine("PALM rejected=\(palmRejectedTotal) maxH=\(palmMaxHTotal)")
        palmRejectedTotal = 0
        palmMaxHTotal = 0
    }
    if let s = seqStartT {
        logLine("GAP max=\(Int(seqGapMax * 1000))")
        if now - s >= 0.15 {
            dumpTrace(reason: lastEndReason.isEmpty ? "release-watchdog" : lastEndReason)
        }
    }
    seqStartT = nil
    lastEndReason = ""
    palmLock = false
    arrivalTimes = []
    mtPhase = .idle
    primaryId = nil
    pairId = nil
    candidateId = nil
    arrival = []
    lateIds = []
    peakCount = 0
    // The whole sequence is over: allow the single-finger path again.
    gBridge?.suppressSingleFinger = false
    // Cover consumed/palm and other tracker paths that do not call
    // endContact, so a hidden cursor cannot survive the final lift.
    gBridge?.showCursor()
}

func up(id: Int, now: Double) {
    guard var c = contacts[id] else { return }
    if palmHeuristicsOn && !c.isPalm && c.frames >= 4 && c.w8Frames * 10 >= c.frames * 9 {
        c.isPalm = true   // wide for its whole life: a palm satellite
    }
    var otherRaw: (Int, Int)? = nil
    if mtPhase == .two {
        let otherId = (id == primaryId) ? pairId : primaryId
        if let oid = otherId, let oc = contacts[oid] { otherRaw = oc.raw }
    }
    contacts.removeValue(forKey: id)
    arrival.removeAll { $0 == id }
    if candidateId == id { candidateId = nil }
    if c.isPalm {
        palmRejectedTotal += 1
        palmMaxHTotal = max(palmMaxHTotal, c.maxHeight)
        if contacts.isEmpty { allUp(now: now) }
        return
    }
    recentUps.append((id: id, t: now, raw: c.raw))
    recentUps.removeAll { now - $0.t > 0.5 }
    switch mtPhase {
    case .one where primaryId == id:
        gBridge?.handle(contact: false, x: c.raw.0, y: c.raw.1)
        if contacts.values.contains(where: { !$0.isPalm }) {
            mtPhase = .consumed
            lastEndReason = "lift"
            logLine("END reason=lift lateIgnored=\(lateContactIgnored)")
        } else {
            lastEndReason = "release-watchdog"
            logLine("END reason=release-watchdog lateIgnored=\(lateContactIgnored)")
        }
        primaryId = nil
    case .two where primaryId == id || pairId == id:
        // Stage G: a confirmed pinch2 / rotate2 gesture in this session must
        // not also produce the tap2 right click (a symmetric pinch moves the
        // centroid very little, so the old movement test alone would fire).
        let tap2Fire = peakCount == 2 && now - twoStartT < TAP2_MAX_SEC && twoMoved < TAP2_MAX_MOVE && otherRaw != nil && !gSession.streamFired
        logLine("TAP2 check peak=\(peakCount) durMs=\(Int((now - twoStartT) * 1000)) moved=\(Int(twoMoved)) stream=\(gSession.streamFired ? 1 : 0) -> \(tap2Fire ? "fire" : "skip")")
        if tap2Fire, let o = otherRaw {
            let cx = Int(((Double(c.raw.0) + Double(o.0)) / 2).rounded())
            let cy = Int(((Double(c.raw.1) + Double(o.1)) / 2).rounded())
            gBridge?.rightClickAt(rawX: cx, rawY: cy)
        }
        gBridge?.endSequence()
        lastEndReason = "two-up"
        logLine("END reason=two-up lateIgnored=\(lateContactIgnored)")
        mtPhase = contacts.values.contains(where: { !$0.isPalm }) ? .consumed : .idle
        primaryId = nil
        pairId = nil
    default:
        break
    }
    if contacts.isEmpty { allUp(now: now) }
}

func recheckUp(id: Int, gen: Int, epoch: Int, startT: Double) {
    if epoch != trackerEpoch { return }
    guard let c = contacts[id], c.gen == gen, c.startT == startT, c.missingSinceT != nil else { return }
    up(id: id, now: uptimeNow())
}

func onNewFinger(id: Int, x: Int, y: Int, now: Double) {
    if palmLock { return }
    beginSequenceIfNeeded(now: now)
    switch mtPhase {
    case .idle:
        mtPhase = .one
        primaryId = id
        peakCount = max(peakCount, 1)
        gBridge?.handle(contact: true, x: x, y: y)
    case .one:
        guard let pid = primaryId, let pc = contacts[pid], let cc = contacts[id] else { return }
        let dist = hypot(Double(x - pc.raw.0), Double(y - pc.raw.1))
        if gBridge?.state == .pending, gBridge?.dragArmed != true, now - pc.startT <= PAIR_WINDOW, dist >= PAIR_MIN_DIST {
            candidateId = id
            candidateSinceT = now
            candidateBaseFrames = cc.frames
        } else {
            markLate(id, now: now)
        }
    case .two:
        markLate(id, now: now)
    case .consumed:
        break
    }
}

func createContact(id: Int, x: Int, y: Int, w: Int, h: Int, now: Double) {
    let palmPresent = contacts.values.contains { $0.isPalm }
    let c = MTContact(id: id, startT: now, startRaw: (x, y), raw: (x, y),
                      lastSeenT: now, frames: 1, height: h, maxHeight: h, width: w,
                      wRun: w >= 8 ? 1 : 0, w8Frames: w >= 8 ? 1 : 0,
                      isPalm: h >= PALM_HEIGHT || (palmHeuristicsOn && palmPresent))
    contacts[id] = c
    if !c.isPalm {
        for u in recentUps where now - u.t <= 0.100 {
            if u.id == id || hypot(Double(x - u.raw.0), Double(y - u.raw.1)) <= 60 {
                logLine("RELAND id=\(id) afterMs=\(Int((now - u.t) * 1000))")
                break
            }
        }
        arrival.append(id)
        arrivalTimes.append(now)
        arrivalTimes.removeAll { now - $0 > 1.0 }
        if palmHeuristicsOn && !palmLock {
            let simultaneous = contacts.values.filter { !$0.isPalm }.count
            let churn = arrivalTimes.filter { now - $0 <= 0.3 }.count
            if simultaneous >= 4 || churn >= 4 {
                palmLock = true
                logLine("PALMLOCK simultaneous=\(simultaneous) churn=\(churn)")
                if mtPhase == .one || mtPhase == .two {
                    gBridge?.cancelContact()
                    mtPhase = .consumed
                    primaryId = nil
                    pairId = nil
                    candidateId = nil
                }
            }
        }
        onNewFinger(id: id, x: x, y: y, now: now)
    }
}

func frameEnd(now: Double) {
    let presentNonPalm = lastPresentIds.filter { contacts[$0]?.isPalm == false }.count
    if seqStartT != nil { peakCount = max(peakCount, presentNonPalm) }
    switch mtPhase {
    case .one:
        if let pid = primaryId, lastPresentIds.contains(pid), let pc = contacts[pid] {
            gBridge?.handle(contact: true, x: pc.raw.0, y: pc.raw.1)
        }
        if let cid = candidateId {
            if let cc = contacts[cid], lastPresentIds.contains(cid),
               let pid = primaryId, let pc = contacts[pid] {
                if gBridge?.state != .pending {
                    markLate(cid, now: now)
                } else if cc.frames - candidateBaseFrames + 1 >= PAIR_MIN_FRAMES,
                          now - candidateSinceT >= PAIR_MIN_PERSIST {
                    let dist = hypot(Double(cc.raw.0 - pc.raw.0), Double(cc.raw.1 - pc.raw.1))
                    gBridge?.cancelContact()
                    logLine("END reason=second-finger lateIgnored=\(lateContactIgnored)")
                    logLine("PAIR t2-t1=\(Int((cc.startT - pc.startT) * 1000)) dist=\(Int(dist))")
                    mtPhase = .two
                    pairId = cid
                    candidateId = nil
                    twoStartT = now
                    twoCentroid = (Double(pc.raw.0 + cc.raw.0) / 2, Double(pc.raw.1 + cc.raw.1) / 2)
                    twoMoved = 0
                    lastEndReason = "second-finger"
                }
            }
        }
    case .two:
        if let a = primaryId, let b = pairId,
           lastPresentIds.contains(a), lastPresentIds.contains(b),
           let ac = contacts[a], let bc = contacts[b] {
            let c = (Double(ac.raw.0 + bc.raw.0) / 2, Double(ac.raw.1 + bc.raw.1) / 2)
            twoMoved += hypot(c.0 - twoCentroid.0, c.1 - twoCentroid.1)
            twoCentroid = c
        }
    default:
        break
    }
    // Stage C/D: record-only N-finger classifier (stage C) that also fires
    // the 3-finger hotkey (stage D). It only reads tracker state. It runs
    // when --mt-log-gestures is on OR the swipe3 / pinch4 actions are enabled.
    if gestureEngineActive { gestureFrameTick(now: now) }
}

func resetTracker() {
    // Stage G: a tracker reset (device removal today, any future caller)
    // must not leave a gesture stream open.
    gestureStreamEndAll(reason: "tracker-reset")
    trackerEpoch += 1
    contacts = [:]
    arrival = []
    lateIds = []
    mtPhase = .idle
    primaryId = nil
    pairId = nil
    candidateId = nil
    peakCount = 0
    seqStartT = nil
    lastEndReason = ""
    palmRejectedTotal = 0
    palmMaxHTotal = 0
    gBridge?.suppressSingleFinger = false
}

func handleDigitizer(report: UnsafeMutablePointer<UInt8>, length: CFIndex) {
    guard length >= 116 else { return }
    let now = uptimeNow()
    struct Seen { var x: Int; var y: Int; var w: Int; var h: Int; var slot: Int }
    var seen: [Int: Seen] = [:]
    var slotOrder: [Int] = []
    var slotStrs: [String] = []
    for i in 0..<10 {
        let off = 1 + i * 11
        let b0 = report[off]
        if b0 & 1 == 1 {
            let id = Int(b0 >> 4)
            let x = Int(report[off + 3]) | (Int(report[off + 4]) << 8)
            let y = Int(report[off + 7]) | (Int(report[off + 8]) << 8)
            let w = Int(report[off + 1])
            let h = Int(report[off + 2])
            if b0 & 0x0E != 0 {
                b0BitsCount += 1
                if !b0BitsWarned {
                    b0BitsWarned = true
                    logLine("B0BITS b0=0x\(String(b0, radix: 16))")
                }
            }
            if seen[id] != nil {
                dupIdCount += 1
                logLine("DUPID id=\(id)")
                continue
            }
            seen[id] = Seen(x: x, y: y, w: w, h: h, slot: i)
            slotOrder.append(id)
            slotStrs.append("\(i):id\(id)@\(x),\(y)w\(w)h\(h)")
        }
    }
    lastPresentIds = Set(seen.keys)
    let scan = Int(report[111]) | (Int(report[112]) << 8) | (Int(report[113]) << 16) | (Int(report[114]) << 24)
    let nNonPalm = seen.keys.filter { id in
        if let c = contacts[id] { return !c.isPalm }
        return (seen[id]?.h ?? 0) < PALM_HEIGHT
    }.count
    let primStr = primaryId.flatMap { contacts[$0] }.map { "\($0.raw.0),\($0.raw.1)" } ?? "-"
    traceRecord(t: Int(now * 1000), rawN: seen.count, n: nNonPalm, scan: scan,
                slots: slotStrs.joined(separator: " "), prim: primStr)
    if mtDebugFrames < 6 {
        mtDebugFrames += 1
        let hex = (0..<116).map { String(format: "%02x", report[$0]) }.joined(separator: " ")
        logLine("MT frame countByte=\(report[115]) seen=\(seen.count) raw: \(hex)")
    }
    // Update or create contacts, in slot order.
    for id in slotOrder {
        let s = seen[id]!
        if var c = contacts[id] {
            if c.missingSinceT == nil {
                let jump = hypot(Double(s.x - c.raw.0), Double(s.y - c.raw.1))
                if jump >= Double(OUTLIER_JUMP) {
                    logLine("OUTLIER id=\(id) jump=\(Int(jump))")
                } else {
                    if !c.isPalm, seqStartT != nil {
                        seqGapMax = max(seqGapMax, now - c.lastSeenT)
                    }
                    c.raw = (s.x, s.y)
                    c.lastSeenT = now
                    c.frames += 1
                }
            } else {
                let jump = hypot(Double(s.x - c.raw.0), Double(s.y - c.raw.1))
                if jump >= Double(REUSE_GUARD) {
                    logLine("GUARD id-reuse id=\(id) dist=\(Int(jump))")
                    up(id: id, now: now)
                    createContact(id: id, x: s.x, y: s.y, w: s.w, h: s.h, now: now)
                    continue
                } else {
                    c.missingSinceT = nil
                    c.raw = (s.x, s.y)
                    c.lastSeenT = now
                    c.frames += 1
                }
            }
            c.height = s.h
            c.maxHeight = max(c.maxHeight, s.h)
            c.width = s.w
            if s.w >= 8 { c.wRun += 1; c.w8Frames += 1 } else { c.wRun = 0 }
            let wasPalm = c.isPalm
            if s.h >= PALM_HEIGHT || (palmHeuristicsOn && c.wRun >= 10) { c.isPalm = true }
            contacts[id] = c
            if !wasPalm && c.isPalm {
                if candidateId == id { candidateId = nil }
                if primaryId == id && mtPhase == .one {
                    let st = gBridge?.state
                    if st == .pending || st == .idle {
                        gBridge?.cancelContact()
                        mtPhase = .consumed
                        primaryId = nil
                        candidateId = nil
                        logLine("PALM intrusion-pending id=\(id)")
                    } else if palmHeuristicsOn && c.wRun >= 10 {
                        // Wide for 10+ frames while scrolling/dragging:
                        // a palm, not a finger. End the contact cleanly
                        // (same call a real lift makes).
                        gBridge?.handle(contact: false, x: c.raw.0, y: c.raw.1)
                        mtPhase = .consumed
                        primaryId = nil
                        candidateId = nil
                        logLine("PALM intrusion-active id=\(id)")
                    }
                }
            }
        } else {
            createContact(id: id, x: s.x, y: s.y, w: s.w, h: s.h, now: now)
        }
    }
    // Mark missing contacts and schedule their per-contact grace check.
    for id in Array(contacts.keys) {
        if seen[id] == nil, var c = contacts[id], c.missingSinceT == nil {
            c.missingSinceT = now
            c.gen += 1
            contacts[id] = c
            let gen = c.gen
            let ep = trackerEpoch
            let st = c.startT
            DispatchQueue.main.asyncAfter(deadline: .now() + LIFT_GRACE) {
                recheckUp(id: id, gen: gen, epoch: ep, startT: st)
            }
        }
    }
    frameEnd(now: now)
}

var gDevice: IOHIDDevice? = nil
var reportBuffers: [UnsafeMutablePointer<UInt8>] = []

let reportCallback: IOHIDReportCallback = { _, _, _, _, reportID, report, reportLength in
    noteFirstReport(reportID)
    // Single-callback routing: with the connect-time Feature GETs in
    // place, a second registered callback on the same device stopped
    // receiving reports entirely (raw probe recorded zero frames,
    // 2026-10-30), while this first callback kept receiving. All
    // probe recording therefore goes through here.
    if rawMode { rawRecord(id: reportID, report: report, reportLength: reportLength); return }
    if stepsMode && !gestureLogMode { stepsRecord(id: reportID, report: report, reportLength: reportLength); return }
    if mtProbeMode { probeRecord(id: reportID, report: report, reportLength: reportLength); return }
    if reportID == 1 { handleDigitizer(report: report, length: reportLength); return }
    guard reportID == 7 && reportLength >= 7 else { return }
    let contact = (report[1] & 1) == 1
    let x = Int(report[2]) | (Int(report[3]) << 8)
    let y = Int(report[4]) | (Int(report[5]) << 8)
    gBridge?.handle(contact: contact, x: x, y: y)
}

let deviceCallback: IOHIDDeviceCallback = { _, result, _, device in
    let prod = IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String ?? "?"
    logLine("DEVICE matched product=\(prod) result=\(String(result, radix: 16))")
    gDevice = device
    connectStamp = Date()
    firstReportLogged = false
    let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 1024)
    reportBuffers.append(buf)
    IOHIDDeviceRegisterInputReportCallback(device, buf, 1024, reportCallback, nil)
    if mtProbeMode || stepsMode || rawMode {
        // Probe recording rides on the engine's own callback (see
        // reportCallback): a second registration stopped receiving
        // once the connect-time Feature GETs were added.
        logLine("PROBE recording via engine callback")
    }
    // Mode trigger (observed 2026-10-30): after the MT probe READ the
    // Feature reports (ID 10, then ID 68), this panel switched from
    // mouse emulation (Report ID 7) to its Digitizer collection
    // (Report ID 1) and stayed there. Reading the Features at connect
    // reproduces the trigger, so the panel returns to multitouch mode
    // by itself after a replug or reboot. READS ONLY -- never write.
    let triggerList: [UInt32]
    switch featureTrigger {
    case "none": triggerList = []
    case "10": triggerList = [10]
    case "68": triggerList = [68]
    case "68,10": triggerList = [68, 10]
    default: triggerList = [10, 68]
    }
    for fid in triggerList {
        var flen: CFIndex = fid == 10 ? 2 : 257
        var fbuf = [UInt8](repeating: 0, count: Int(flen))
        let t0 = Date()
        let fr = IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, CFIndex(fid), &fbuf, &flen)
        let took = Int(Date().timeIntervalSince(t0) * 1000)
        logLine("FEATURE GET id=\(fid) result=0x\(String(fr, radix: 16)) len=\(flen) took=\(took)ms (trigger=\(featureTrigger))")
    }
    gEngine?.deviceConnected = true
}

let removalCallback: IOHIDDeviceCallback = { _, _, _, _ in
    logLine("DEVICE removed")
    // Stage M: never leave a synthesized momentum glide running for a
    // detached panel.
    momentumCancel()
    // Stage G: a cable pull / panel sleep is a contact break; close the
    // streams before the tracker state is discarded.
    gestureStreamEndAll(reason: "device-removed")
    gBridge?.forceUp()
    gEngine?.deviceConnected = false
    resetTracker()
}

public final class TouchEngine {
    public init() {}

    public func configure(scrollVariant value: String, scrollMomentum: Bool, momentumTau tau: Double) {
        scrollVariant = ["continuous", "nophase", "classic"].contains(value) ? value : "continuous"
        scrollMomentumOn = scrollMomentum
        momentumTau = tau.isFinite && tau > 0 ? tau : 0.30
    }

    var manager: IOHIDManager? = nil
    var tickTimer: Timer? = nil
    var pollTimer: Timer? = nil
    var retryTimer: Timer? = nil
public var enabled = false
public var deviceConnected = false
public var openResult: Int = -1
public var statusNote = "未起動"
public private(set) var inputMonitoringAccessRawValue = 2

    public func start() {
        if enabled { return }
        // The standalone app performs these launch-time initializations from
        // AppDelegate before opening the seized HID device. Keep the same
        // ordering in the integrated engine so gesture callbacks can update
        // connection state and multi-finger actions have their hotkeys.
        gEngine = self
        prepareSwipe3Hotkeys()
        guard let target = pickTargetDisplay() else {
            statusNote = "対象ディスプレイ待ち（スリープ中？）"
            logLine("WAIT target display not listed; retry in 5s")
            retryTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { _ in
                self.start()
            }
            return
        }
        clampRect = target.rect
        let access = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
        inputMonitoringAccessRawValue = Int(access.rawValue)
        if access.rawValue == 2 {
            _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
            let requestedAccess = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
            inputMonitoringAccessRawValue = Int(requestedAccess.rawValue)
        }
        logLine("ACCESS input_monitoring=\(inputMonitoringAccessName(inputMonitoringAccessRawValue))")
        if inputMonitoringAccessRawValue == 1 {
            enabled = true
            deviceConnected = false
            openResult = -1
            statusNote = "入力監視の許可が必要です"
            logLine("WARNING input monitoring access denied")
            return
        }
        let bridge = Bridge(rect: target.rect, displayID: target.id)
        gBridge = bridge
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching: [String: Any] = [
            kIOHIDVendorIDKey as String: 0x04F3,
            kIOHIDProductIDKey as String: 0x8512,
        ]
        IOHIDManagerSetDeviceMatching(m, matching as CFDictionary)
        IOHIDManagerRegisterDeviceMatchingCallback(m, deviceCallback, nil)
        IOHIDManagerRegisterDeviceRemovalCallback(m, removalCallback, nil)
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let res = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
        manager = m
        openResult = Int(res)
        enabled = true
        if res == 0 {
            statusNote = "有効（seize 中）"
        } else {
            // Stage C2 §4: if the seize fails, another process probably
            // holds the device (e.g. the normal instance still running);
            // without this warning the test build silently gets no input.
            statusNote = "有効（開けませんでした 0x\(String(res, radix: 16))・別のプロセスが占有中の可能性）"
            logLine("WARNING seize failed result=0x\(String(res, radix: 16)) -- the device may be held by another process (quit the other TouchBridge instance and restart)")
        }
        let r = target.rect
        logLine("ENGINE start open_result=0x\(String(res, radix: 16)) target_id=\(target.id) rect=(\(r.origin.x),\(r.origin.y)) \(r.width)x\(r.height) ax_trusted=\(AXIsProcessTrusted())")
        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { _ in gBridge?.tick() }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in gBridge?.pollCursor() }
    }

    public func refreshInputMonitoringAccess() {
        inputMonitoringAccessRawValue = Int(IOHIDCheckAccess(kIOHIDRequestTypeListenEvent).rawValue)
    }

    public func stop() {
        // Stage M: cut any running momentum glide before tearing down.
        momentumCancel()
        // Stage G: never leave a pinch2 / rotate2 stream without its phase 4
        // (toggle off, menu quit, termination).
        gestureStreamEndAll(reason: "engine-stop")
        tickTimer?.invalidate(); tickTimer = nil
        pollTimer?.invalidate(); pollTimer = nil
        retryTimer?.invalidate(); retryTimer = nil
        gBridge?.forceUp()
        if let m = manager {
            IOHIDManagerClose(m, IOOptionBits(kIOHIDOptionsTypeNone))
            manager = nil
        }
        gBridge = nil
        enabled = false
        deviceConnected = false
        statusNote = "無効"
        logLine("ENGINE stop (seize released)")
    }
}

var gEngine: TouchEngine? = nil

// ---- multitouch probe mode (--mt-probe) ----
// Standalone probe binaries cannot open this device: the Input
// Monitoring grant belongs to this app bundle (a bare /tmp binary got
// an exclusive-access error and zero reports on 2026-10-30). So the
// probe lives inside the app: same seize path as the engine, records
// ALL report IDs for 20s from the first touch, then reads the Feature
// reports (standard ID 10 first, vendor ID 68 last) and quits.
var probeCounts: [Int: Int] = [:]
var probeSamples: [Int: [String]] = [:]
var probeLast: [Int: [UInt8]] = [:]
var probeFirstTouch: Date? = nil
var probeTimer: Timer? = nil
var probeStart = Date()
let mtProbeMode = CommandLine.arguments.contains("--mt-probe")
let gestureLogMode = CommandLine.arguments.contains("--mt-log-gestures")
// Stage D1: send the system hotkey when a 3-finger swipe is confirmed.
// ON by default; --swipe3-actions=off returns to record-only. The gesture
// recorder runs in either mode (detailed LAND/CLASS/SESSION logs still
// only when --mt-log-gestures is given).
let swipe3ActionsOn: Bool = {
    if let a = CommandLine.arguments.first(where: { $0.hasPrefix("--swipe3-actions=") }) {
        return String(a.dropFirst("--swipe3-actions=".count)) != "off"
    }
    return true
}()
// Stage D1: left/right swipe direction hypothesis can be flipped on the
// command line without a rebuild; default follows natural scrolling.
let swipe3Invert = CommandLine.arguments.contains("--swipe3-invert")
// Stage E: thumb + 3-finger pinch actions. ON by default;
// --pinch4-actions=off returns to record-only.
let pinch4ActionsOn: Bool = {
    if let a = CommandLine.arguments.first(where: { $0.hasPrefix("--pinch4-actions=") }) {
        return String(a.dropFirst("--pinch4-actions=".count)) != "off"
    }
    return true
}()
// Stage E: hypothesis is pinch-in -> Apps, pinch-out -> Show Desktop.
// --pinch4-invert swaps the two without a rebuild.
let pinch4Invert = CommandLine.arguments.contains("--pinch4-invert")
// Stage G: 2-finger pinch / rotate gesture events. Both are ON by default;
// --pinch2-actions=off / --rotate2-actions=off return to record-only (the
// CLASS2 / SESSION records keep working, nothing is posted).
let pinch2ActionsOn: Bool = {
    if let a = CommandLine.arguments.first(where: { $0.hasPrefix("--pinch2-actions=") }) {
        return String(a.dropFirst("--pinch2-actions=".count)) != "off"
    }
    return true
}()
let rotate2ActionsOn: Bool = {
    if let a = CommandLine.arguments.first(where: { $0.hasPrefix("--rotate2-actions=") }) {
        return String(a.dropFirst("--rotate2-actions=".count)) != "off"
    }
    return true
}()
// Stage G: per-stream amount adjustment. Pinch gain scales every
// "(dist/prevDist)-1" amount; rotate gain scales every degree amount.
// --rotate2-invert flips the rotation sign only.
var PINCH2_GAIN: Double = 1.0
var ROTATE2_GAIN: Double = 1.0
let rotate2Invert = CommandLine.arguments.contains("--rotate2-invert")
// Stage F: one-finger right-edge (notification center) and top-right-corner
// (control center) actions. ON by default; --edge-actions=off disables both.
let edgeActionsOn: Bool = {
    if let a = CommandLine.arguments.first(where: { $0.hasPrefix("--edge-actions=") }) {
        return String(a.dropFirst("--edge-actions=".count)) != "off"
    }
    return true
}()
let gestureEngineActive = gestureLogMode || swipe3ActionsOn || pinch4ActionsOn || pinch2ActionsOn || rotate2ActionsOn
let stepsMode = CommandLine.arguments.contains("--mt-probe-steps")
let rawMode = CommandLine.arguments.contains("--mt-probe-raw")
let featureTrigger: String = CommandLine.arguments.first(where: { $0.hasPrefix("--feature-trigger=") }).map { String($0.dropFirst("--feature-trigger=".count)) } ?? "both"
var scrollVariant: String = CommandLine.arguments.first(where: { $0.hasPrefix("--scroll-variant=") }).map { String($0.dropFirst("--scroll-variant=".count)) } ?? "continuous"
// Stage M: synthesized trackpad-style scroll momentum after a one-finger
// scroll lifts. ON by default; --scroll-momentum=off disables it. The
// decay time constant is tunable with --momentum-tau=<seconds>
// (default 0.30, exponential decay v *= exp(-dt/tau)).
var scrollMomentumOn: Bool = {
    if let a = CommandLine.arguments.first(where: { $0.hasPrefix("--scroll-momentum=") }) {
        let v = String(a.dropFirst("--scroll-momentum=".count))
        if v != "on" && v != "off" { logLine("WARN unknown --scroll-momentum=\(v) (treated as on)") }
        return v != "off"
    }
    return true
}()
var momentumTau: Double = 0.30
// Palm heuristics (stage A: churn lock, adjacent-palm propagation, Width
// persistence) are OFF by default (stage C2 §1). The stage C run showed
// them rejecting official 4-finger gestures and fast two-finger taps.
// Off leaves only the plain Height >= PALM_HEIGHT exclusion. Turn them on
// explicitly with --palm-heuristics=on.
let palmHeuristicsOn = CommandLine.arguments.contains("--palm-heuristics=on")
var dclickIntervalOverride: Double? = nil
var dtapHoldEnabled = false
var scrollVariantLogged = false
var scrollCarryY = 0.0
var scrollCarryX = 0.0
var connectStamp = Date()
var firstReportLogged = false

func noteFirstReport(_ id: UInt32) {
    if !firstReportLogged {
        firstReportLogged = true
        logLine("FIRST REPORT id=\(id) msSinceConnect=\(Int(Date().timeIntervalSince(connectStamp) * 1000))")
    }
}

// MARK: - Gesture logging mode (--mt-log-gestures, stage C, RECORD ONLY)
// Purpose: record how 2/3/4-finger contacts would be classified, so the
// thresholds can be tuned on real hardware before anything is sent.
// This module NEVER posts an event: it only reads the tracker (contacts,
// lastPresentIds) and gBridge.state / dragArmed. It is entirely inert
// unless --mt-log-gestures is present; the only hooks into the normal
// path are one guarded call at the end of frameEnd and one at the top of
// allUp. Nothing else in the tracker or Bridge is touched.
//
// Spec: notes/request_pico_20261030_multifinger_log.md (stage C),
// revised by notes/request_pico_20261030_stageC2.md (stage C2 fixes A-D).
// 2-finger branch: design_20261030_multifinger.md §1.1.
// 3/4-finger: design_20261030_official_gestures.md §4.1/§4.2.
let GEST_MAX_CONTACTS = 5
let LAND3_WINDOW: Double = 0.300   // s from the first contact for a 3rd finger
let LAND4_WINDOW: Double = 0.350   // s from the first contact for a 4th finger
let DECIDE2: Double = 18.0         // raw; 2-finger decision threshold (stage C2 §C: was 24, now = TAP2_MAX_MOVE)
let ROT2_MIN_DEG: Double = 15.0    // deg; rotation trigger
// Stage G: the rotate2 gesture stream starts earlier than the CLASS2 label
// (12 deg: the stage C logs never exceeded 14.7 deg, so 15 would miss it).
let ROTATE2_START_DEG: Double = 12.0
let HOLD3_SEC: Double = 0.35       // s; 3-finger "held still" branch
let SWIPE3_DIST: Double = 80.0     // raw; 3/4-finger swipe / drag distance
let SWIPE3_AXIS: Double = 1.5      // |dy| >= 1.5|dx| (or the transpose)
let SWIPE3_COMMIT_GATE: Double = 0.150 // s; no 3-finger swipe commit before this (stage C2 §B)
let SWIPE3_AGREE_FRAC: Double = 0.6    // x SWIPE3_DIST: per-finger agreement distance (48 raw)
let SWIPE3_AGREE_COS: Double = 0.7     // per-finger direction must agree with the accumulated move
let TAP3_MAX_MOVE: Double = 30.0   // raw; tap3: every finger stays within this of where it landed
let PINCH2_RATIO: Double = 1.2     // |dd| >= 1.2|dc| -> pinch
let PINCH_IN_RATIO: Double = 0.8   // R_ratio <= 0.8 -> pinch-in
let PINCH_OUT_RATIO: Double = 1.25 // R_ratio >= 1.25 -> pinch-out
// Stage D1: after a 3-finger swipe is confirmed, ignore further
// confirmations for this long (one key per touch session in practice).
let SWIPE3_COOLDOWN: Double = 0.600
// Stage D2: classify drag4 only after this much time since the first
// contact, so a genuine pinch is not pre-empted by centroid travel.
let DRAG4_HOLD_SEC: Double = 0.400
// Stage D3: the 3-finger swipe distance is measured over the last
// SWIPE3_WINDOW seconds instead of the whole session, so a slow drift
// while the fingers rest cannot accumulate into a false swipe. The
// existing logs have no frame-level movement series, so the window is
// adjustable on the command line (--swipe3-window=<seconds>).
var SWIPE3_WINDOW: Double = 0.50
// Stage D3: a 3rd finger may still upgrade a 2-finger session within this
// long from the first contact. The 300 ms landing window is too short for
// a deliberate "place, pause, then swipe" motion.
let PROMOTE3_MAX_T: Double = 0.600
// Stage E: no 4-finger class may be confirmed before this long from the
// 4-finger baseline (the 4th finger's acceptance), so a pinch never fires
// on the landing frame. One action per session, and never twice within
// PINCH4_COOLDOWN (the swipe3 cooldown's counterpart).
let PINCH4_COMMIT_GATE: Double = 0.060   // was 0.150: fast pinches (~30% in the 2026-10-31 log) ended before the gate and never fired
let PINCH4_COOLDOWN: Double = 0.5   // was 1.0: 7 of 27 pinches in the 2026-10-31 test came 0.84-0.96 s after the previous one and were skipped
// Stage E: the pinch thresholds PINCH_IN_RATIO / PINCH_OUT_RATIO above are
// unchanged from stage C2 (the D2 R distribution sits well inside them).
let pinch4AppsPath = "/System/Applications/Apps.app"

// ---- Stage D1: symbolic hotkeys (READ ONLY) ----
// com.apple.symbolichotkeys -> AppleSymbolicHotKeys -> "<id>" ->
//   { enabled: Bool, value: { parameters: [ascii, keycode, modifierFlags] } }
// The four IDs used by the 3-finger swipes and ID 36 (Show Desktop, stage
// E) are read, at launch.
// Nothing here ever writes to preferences.
struct Swipe3Hotkey {
    let id: Int
public var enabled: Bool
    var keycode: Int
    var flags: UInt64
    var readFromSettings: Bool
}

// Design table (design_20261030_official_gestures.md §3.1). Used only as
// the fallback when the settings cannot be read at all.
// Stage E adds ID 36 (Show Desktop = F11, keycode 103, Fn). Stage F adds
// ID 163 (Notification Center = F10, keycode 109, Fn). They are read (and
// only read) here too, so the log shows whether each action can be sent.
let swipe3DesignHotkeys: [Int: (keycode: Int, flags: UInt64)] = [
    32: (126, 0x840000),   // Mission Control: Up, Control+Fn
    33: (125, 0xA40000),   // App Expose: Down, Control+Fn+NumericPad
    36: (103, 0x800000),   // Show Desktop: F11, Fn
    79: (123, 0x840000),   // left space: Left, Control+Fn
    81: (124, 0x840000),   // right space: Right, Control+Fn
    163: (109, 0x800000),  // Notification Center: F10, Fn (stage F)
]
var swipe3Hotkeys: [Int: Swipe3Hotkey] = [:]

func prepareSwipe3Hotkeys() {
    let domain = "com.apple.symbolichotkeys" as CFString
    let raw = CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString, domain)
    let all = raw as? [String: Any]
    if all == nil {
        logLine("HOTKEY read failed (com.apple.symbolichotkeys/AppleSymbolicHotKeys); using design-table values")
    }
    for id in [32, 33, 36, 79, 81, 163] {
        let design = swipe3DesignHotkeys[id]!
        var hk = Swipe3Hotkey(id: id, enabled: true, keycode: design.keycode,
                              flags: design.flags, readFromSettings: false)
        var present = true
        if let all = all {
            if let entry = all[String(id)] as? [String: Any] {
                hk.enabled = (entry["enabled"] as? NSNumber)?.boolValue ?? false
                var params: [Any]? = nil
                if let v = entry["value"] as? [String: Any] {
                    params = v["parameters"] as? [Any]
                }
                if params == nil { params = entry["parameters"] as? [Any] }
                if let p = params, p.count >= 3,
                   let kc = (p[1] as? NSNumber)?.intValue,
                   let fl = (p[2] as? NSNumber)?.uint64Value {
                    hk.keycode = kc
                    hk.flags = fl
                    hk.readFromSettings = true
                } else {
                    logLine("WARNING hotkey id=\(id) parameters unreadable; using design key=\(design.keycode) mods=0x\(String(design.flags, radix: 16))")
                }
            } else {
                present = false
                hk.enabled = false
            }
        }
        if !present {
            logLine("WARNING hotkey id=\(id) not present in settings (treated as disabled)")
        } else if !hk.enabled {
            logLine("WARNING hotkey id=\(id) disabled")
        } else if hk.readFromSettings && (hk.keycode != design.keycode || hk.flags != design.flags) {
            logLine("HOTKEY id=\(id) differs from design: read key=\(hk.keycode) mods=0x\(String(hk.flags, radix: 16)) design key=\(design.keycode) mods=0x\(String(design.flags, radix: 16)) (using read value)")
        } else {
            logLine("HOTKEY id=\(id) enabled key=\(hk.keycode) mods=0x\(String(hk.flags, radix: 16)) source=\(hk.readFromSettings ? "com.apple.symbolichotkeys" : "design-default")")
        }
        swipe3Hotkeys[id] = hk
    }
    // Stage F: the control-center shortcut has no symbolic-hotkey ID on this
    // Mac (Fn+C was pressed by hand to confirm), so nothing is read for it;
    // the fixed values are logged once at launch.
    logLine("HOTKEY controlcenter fixed fn+c key=8 mods=0x800000")
}

struct Swipe3Action {
    let direction: String
    let name: String
    let id: Int
}

// Left swipe -> next (right) space by default: the content follows the
// finger, like natural scrolling. --swipe3-invert swaps the two.
func swipe3Action(for cls: String) -> Swipe3Action? {
    switch cls {
    case "swipe-up":
        return Swipe3Action(direction: "up", name: "MissionControl", id: 32)
    case "swipe-down":
        return Swipe3Action(direction: "down", name: "AppExpose", id: 33)
    case "swipe-left":
        return swipe3Invert
            ? Swipe3Action(direction: "left", name: "SpaceLeft", id: 79)
            : Swipe3Action(direction: "left", name: "SpaceRight", id: 81)
    case "swipe-right":
        return swipe3Invert
            ? Swipe3Action(direction: "right", name: "SpaceRight", id: 81)
            : Swipe3Action(direction: "right", name: "SpaceLeft", id: 79)
    default:
        return nil
    }
}

var swipe3LastConfirmT: Double = -1e9
// Stage F: shared cooldown stamp for the right-edge / corner actions.
var edgeActionLastT: Double = -1e9

func swipe3WarpPoint() -> CGPoint? {
    guard let b = gBridge else { return nil }
    let fs = Array(gSession.fingers.prefix(3))
    guard let c = gestureCentroid(fs) else { return nil }
    return b.toGlobal(x: Int(c.0.rounded()), y: Int(c.1.rounded()))
}

// Called exactly once when a 3-finger swipe is confirmed (the classifier
// freezes classLabel), i.e. at the commit instant, not on release.
func swipe3Fire(cls: String, dist: Double, now: Double) {
    guard swipe3ActionsOn, let act = swipe3Action(for: cls) else { return }
    let since = now - swipe3LastConfirmT
    if since < SWIPE3_COOLDOWN {
        swipe3ActionLog("ACTION swipe3 \(act.direction) -> \(act.name) skipped cooldown sinceMs=\(Int((since * 1000).rounded()))")
        return
    }
    swipe3LastConfirmT = now
    guard let hk = swipe3Hotkeys[act.id], hk.enabled else {
        swipe3ActionLog("ACTION swipe3 \(act.direction) -> \(act.name) skipped (hotkey id=\(act.id) disabled or unreadable)")
        return
    }
    let t = Int(((now - gSession.baselineT) * 1000).rounded())
    swipe3ActionLog("ACTION swipe3 \(act.direction) -> \(act.name) id=\(act.id) key=\(hk.keycode) mods=0x\(String(hk.flags, radix: 16)) t=\(t) dist=\(Int(dist.rounded()))")
    postSwipe3Hotkey(direction: act.direction, name: act.name,
                     keycode: hk.keycode, flags: hk.flags, at: swipe3WarpPoint())
}

// ---- Stage E: pinch4 actions (thumb + 3 fingers) ----
var pinch4LastConfirmT: Double = -1e9

// Same warp convention as swipe3WarpPoint (stage D1): the touch centroid of
// the 4 baseline fingers, in global display coordinates.
func pinch4WarpPoint() -> CGPoint? {
    guard let b = gBridge else { return nil }
    let fs = Array(gSession.fingers.prefix(4))
    guard let c = gestureCentroid(fs) else { return nil }
    return b.toGlobal(x: Int(c.0.rounded()), y: Int(c.1.rounded()))
}

// True when /System/Applications/Apps.app is the frontmost application.
// Two independent checks: the bundle identifier (read from the app's
// Info.plist at call time) and the resolved bundle URL path.
func pinch4AppsIsFrontmost() -> Bool {
    guard let front = NSWorkspace.shared.frontmostApplication else { return false }
    let appURL = URL(fileURLWithPath: pinch4AppsPath)
    if let a = Bundle(url: appURL)?.bundleIdentifier,
       let b = front.bundleIdentifier, a == b {
        return true
    }
    guard let f = front.bundleURL?.resolvingSymlinksInPath().standardizedFileURL else { return false }
    return f.path == appURL.resolvingSymlinksInPath().standardizedFileURL.path
}

// Called exactly once when a 4-finger pinch is confirmed (gestureClassify4
// sets classLabel = pinch-in / pinch-out at that instant, so this cannot run
// twice in one session). Every log line starts with the spec's
// "ACTION pinch4 <in|out> -> <Apps|ShowDesktop> R=<ratio> t=<ms>".
// `dir` in the log is the EFFECTIVE action: --pinch4-invert swaps the two,
// and the log always names what was actually done.
func pinch4Fire(cls: String, rr: Double, now: Double) {
    guard pinch4ActionsOn else { return }
    var dir = cls == "pinch-in" ? "in" : "out"
    if pinch4Invert { dir = dir == "in" ? "out" : "in" }
    let name = dir == "in" ? "Apps" : "ShowDesktop"
    let r = String(format: "%.2f", rr)
    let t = Int(((now - gSession.baselineT) * 1000).rounded())
    let since = now - pinch4LastConfirmT
    if since < PINCH4_COOLDOWN {
        swipe3ActionLog("ACTION pinch4 \(dir) -> \(name) R=\(r) t=\(t) skipped cooldown sinceMs=\(Int((since * 1000).rounded()))")
        return
    }
    pinch4LastConfirmT = now

    if dir == "in" {
        if pinch4AppsIsFrontmost() {
            swipe3ActionLog("ACTION pinch4 in -> \(name) R=\(r) t=\(t) skipped (already frontmost)")
            return
        }
        let opened = NSWorkspace.shared.open(URL(fileURLWithPath: pinch4AppsPath))
        swipe3ActionLog("ACTION pinch4 in -> \(name) R=\(r) t=\(t) opened=\(opened ? 1 : 0)")
        return
    }

    guard let hk = swipe3Hotkeys[36], hk.enabled else {
        swipe3ActionLog("ACTION pinch4 out -> \(name) R=\(r) t=\(t) skipped (hotkey id=36 disabled or unreadable)")
        return
    }
    postHotkeyAction("pinch4 out -> \(name) R=\(r) t=\(t)",
                     keycode: hk.keycode, flags: hk.flags, at: pinch4WarpPoint())
}

struct GestureFinger {
    let id: Int
    let startT: Double      // contact start (uptime)
    let landedT: Double     // moment this recorder accepted it
    let height: Int         // Height at landing (thumb vs finger data)
    let width: Int          // Width at landing
    let landingPos: (Double, Double) // raw position at touch-down (contact startRaw)
    var maxMove: Double     // max distance from landingPos seen while live
}

// Stage D3: one frame of 3-finger movement, kept for the sliding window.
// `vx`/`vy` are the average per-ID movement that gestureAccumulateMovement
// adds to accC; `deltas` keeps the same movement per ID for the agreement
// check.
struct Swipe3Sample {
    let t: Double
    let vx: Double
    let vy: Double
    let deltas: [Int: (Double, Double)]
}

struct GestureSession {
    var active = false
    var t1: Double = 0                 // first contact of the session
    var lastNonPalmT: Double = 0
    var peak = 0                       // max simultaneous non-palm contacts (<=5)
    var fingers: [GestureFinger] = []  // landed, in arrival order
    var classLabel = ""                // final label; frozen once set
    var provisional = ""               // Stage D3: not final (hold3 / CLASS2)
    // Stage G: a pinch2 / rotate2 gesture stream was started for this
    // session. A confirmed 2-finger gesture must not also end in the tap2
    // right click (a symmetric pinch barely moves the centroid).
    var streamFired = false
    var stage = 0                      // 0, or 2/3/4/5 = baseline stage
    var baselineT: Double = 0
    var basePos: [Int: (Double, Double)] = [:] // per-ID position at the stage baseline
    var d0: Double = 0                 // 2-finger baseline distance
    var theta0: Double = 0             // 2-finger baseline angle (rad)
    var accC: (Double, Double) = (0, 0) // accumulated per-ID movement average
    var prevPos: [Int: (Double, Double)] = [:]
    var swipe3Samples: [Swipe3Sample] = [] // Stage D3: 3-finger window (stage 3)
    var pinch4Base: [Int: (Double, Double)] = [:] // fixed ID set at the 4th-finger baseline
    var pathLen: Double = 0            // centroid path length (tap check)
    var pathPrev: (Double, Double)? = nil
    var lastDC: Double = 0
    var lastDD: Double = 0
    var lastDTH: Double = 0
    var lastDX: Double = 0
    var lastDY: Double = 0
    var lastRR: Double = 0
    // Stage D2: R_ratio over the WHOLE 4-finger session, not frozen at the
    // classification instant (the old value was cut off at the threshold).
    var r4Min: Double = .infinity
    var r4Max: Double = -.infinity
    var r4End: Double = 0
    var r4Samples: Int = 0
}

var gSession = GestureSession()

/// タッチの診断ログの置き場（~/Library/Logs/StudioLamp）。
let touchLogDir = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Logs/StudioLamp")
let gestureLogDir = touchLogDir
var gestureLogHandle: FileHandle? = nil

func gestureEnsureLogFile() -> FileHandle? {
    if let h = gestureLogHandle { return h }
    try? FileManager.default.createDirectory(atPath: gestureLogDir, withIntermediateDirectories: true)
    let p = gestureLogDir + "/mt_gestures.log"
    if !FileManager.default.fileExists(atPath: p) {
        FileManager.default.createFile(atPath: p, contents: nil)
    }
    let h = FileHandle(forWritingAtPath: p)
    h?.seekToEndOfFile()
    gestureLogHandle = h
    return h
}

// Detailed recorder log (LAND/CLASS/SESSION): only with --mt-log-gestures.
// Stage D1 sends hotkeys without that flag, so these must not leak into
// TouchBridge.log in normal runs; ACTION lines use swipe3ActionLog below.
func gestureLog(_ s: String) {
    guard gestureLogMode else { return }
    logLine(s)
    let line = "[\(logDateFmt.string(from: Date()))] " + s + "\n"
    if let d = line.data(using: .utf8) { gestureEnsureLogFile()?.write(d) }
}

// Stage D1: always logged (normal log and, when active, mt_gestures.log).
// Stage E routes the pinch4 ACTION lines through here as well.
func swipe3ActionLog(_ s: String) {
    logLine(s)
    guard gestureLogMode else { return }
    let line = "[\(logDateFmt.string(from: Date()))] " + s + "\n"
    if let d = line.data(using: .utf8) { gestureEnsureLogFile()?.write(d) }
}

func gestureWriteOnly(_ s: String) {
    if let d = s.data(using: .utf8) { gestureEnsureLogFile()?.write(d) }
}

func gesturePresentNonPalm() -> [MTContact] {
    contacts.values.filter { !$0.isPalm && lastPresentIds.contains($0.id) }
}

// A finger counts only while the same contact (same startT) is still live.
func gestureLive(_ f: GestureFinger) -> MTContact? {
    guard lastPresentIds.contains(f.id), let c = contacts[f.id],
          c.startT == f.startT, !c.isPalm else { return nil }
    return c
}

func gestureCentroid(_ fs: [GestureFinger]) -> (Double, Double)? {
    var sx = 0.0, sy = 0.0, n = 0
    for f in fs {
        if let c = gestureLive(f) {
            sx += Double(c.raw.0); sy += Double(c.raw.1); n += 1
        }
    }
    guard n > 0 else { return nil }
    return (sx / Double(n), sy / Double(n))
}

// Stage C2 §A: movement is the average displacement of the IDs that were
// present in the previous frame, accumulated frame by frame. The raw
// centroid is never used, so a finger landing or lifting cannot make the
// movement jump.
// Stage D3: also returns this frame's average movement and the per-ID
// deltas, so the 3-finger classifier can keep a time-stamped series and
// judge the swipe over a sliding window.
@discardableResult
func gestureAccumulateMovement(_ fs: [GestureFinger])
    -> (vx: Double, vy: Double, deltas: [Int: (Double, Double)]) {
    var cur: [Int: (Double, Double)] = [:]
    for f in fs {
        if let c = gestureLive(f) { cur[f.id] = (Double(c.raw.0), Double(c.raw.1)) }
    }
    var vx = 0.0, vy = 0.0, n = 0
    var deltas: [Int: (Double, Double)] = [:]
    for (id, p) in gSession.prevPos {
        guard let q = cur[id] else { continue }
        let dx = q.0 - p.0
        let dy = q.1 - p.1
        deltas[id] = (dx, dy)
        vx += dx
        vy += dy
        n += 1
    }
    var ax = 0.0, ay = 0.0
    if n > 0 {
        ax = vx / Double(n)
        ay = vy / Double(n)
        gSession.accC.0 += ax
        gSession.accC.1 += ay
    }
    gSession.prevPos = cur
    return (ax, ay, deltas)
}

// Mean distance over all pairs of the given positions (translation-free).
func gesturePairMean(_ pos: [Int: (Double, Double)]) -> (mean: Double, pairs: Int) {
    let ids = pos.keys.sorted()
    guard ids.count >= 2 else { return (0, 0) }
    var sum = 0.0, pairs = 0
    for i in 0..<(ids.count - 1) {
        for j in (i + 1)..<ids.count {
            guard let a = pos[ids[i]], let b = pos[ids[j]] else { continue }
            sum += hypot(b.0 - a.0, b.1 - a.1)
            pairs += 1
        }
    }
    return pairs > 0 ? (sum / Double(pairs), pairs) : (0, 0)
}

// Stage C2 §A / Stage D3: a 3-finger swipe needs agreement -- at least 2
// of the 3 fingers moved SWIPE3_AGREE_FRAC x SWIPE3_DIST, and each of
// those moved in the accumulated direction (cos >= 0.7). Stage D3 applies
// the same sliding window as the distance: each finger's movement is the
// sum of its per-frame deltas inside SWIPE3_WINDOW, not its displacement
// from the stage baseline.
func gestureSwipe3Consensus(_ fs: [GestureFinger], dir: (Double, Double)) -> Bool {
    let dl = hypot(dir.0, dir.1)
    guard dl > 0.001 else { return false }
    let need = SWIPE3_DIST * SWIPE3_AGREE_FRAC
    var moved: [Int: (Double, Double)] = [:]
    for s in gSession.swipe3Samples {
        for (id, d) in s.deltas {
            var m = moved[id] ?? (0.0, 0.0)
            m.0 += d.0
            m.1 += d.1
            moved[id] = m
        }
    }
    var agree = 0
    for f in fs {
        guard gestureLive(f) != nil, let m = moved[f.id] else { continue }
        let ml = hypot(m.0, m.1)
        guard ml >= need else { continue }
        let cosv = (m.0 * dir.0 + m.1 * dir.1) / (ml * dl)
        if cosv >= SWIPE3_AGREE_COS { agree += 1 }
    }
    return agree >= 2
}

func gestureAngleDelta(_ a: Double, _ b: Double) -> Double {
    var d = (a - b) * 180.0 / Double.pi
    while d > 180 { d -= 360 }
    while d < -180 { d += 360 }
    return d
}

// ---- Stage G: 2-finger pinch / rotate gesture streams ----
// Spec: notes/request_pico_20261030_stageG.md. The recipe is fixed (Claude's
// on-device probe, notes/claude_test_20261030_gesture_events.md):
//   CGEvent type 29 (gesture), field 110 = 8 (pinch) / 5 (rotate),
//   field 113 = amount (double), field 132 = phase (1 began / 2 changed /
//   4 ended), posted to .cghidEventTap with the cursor warped to the
//   2-finger centroid first.
// Field 110 is hard-guarded to 8 and 5 below: the other values (16, 23, 24,
// 27, ...) can trigger system gestures and are never sent.
//
// Pinch and rotate are two INDEPENDENT streams:
//  - pinch starts when gestureClassify2 confirms "pinch" (the existing
//    18-raw / 1.2-ratio thresholds are unchanged); the accumulated distance
//    ratio (d / d0) is sent as the first change event so the motion that
//    caused the confirmation is not lost;
//  - rotate starts when the frame-by-frame accumulated angle reaches
//    ROTATE2_START_DEG (12 deg); the accumulated angle is sent as the first
//    change event, then each frame's wrapped delta.
// Both end on: either of the two contact IDs disappearing, a 3rd finger
// being accepted (PROMOTE3), the session ending, device removal, engine
// stop, or app termination. A stream that ended never restarts inside the
// same session (the safe reading of "ID swap / re-landing").
let GESTURE_EVENT_TYPE: UInt32 = 29
let GESTURE_FIELD_KIND: UInt32 = 110
let GESTURE_FIELD_AMOUNT: UInt32 = 113
let GESTURE_FIELD_PHASE: UInt32 = 132
let GESTURE_KIND_PINCH: Int64 = 8
let GESTURE_KIND_ROTATE: Int64 = 5
let GESTURE_PHASE_BEGIN: Int64 = 1
let GESTURE_PHASE_CHANGE: Int64 = 2
let GESTURE_PHASE_END: Int64 = 4

struct Pinch2Stream {
    var active = false
    var closed = false          // ended once this session: never restart
    var lastDist: Double = 0
    var pendingFirst: Double? = nil   // accumulated amount for the 1st change
    var frames = 0              // change events posted
    var total: Double = 1.0     // product of the distance ratios (physical)
    var lastPoint: CGPoint? = nil
}

struct Rotate2Stream {
    var active = false
    var closed = false
    var lastAngle: Double? = nil
    var accumDeg: Double = 0    // physical accumulated angle (raw axes)
    var frames = 0
    var totalDeg: Double = 0    // net degrees actually sent (after gain/invert)
    var lastPoint: CGPoint? = nil
}

var pinch2Stream = Pinch2Stream()
var rotate2Stream = Rotate2Stream()

func gestureStreamReset() {
    pinch2Stream = Pinch2Stream()
    rotate2Stream = Rotate2Stream()
}

// The one and only place a type-29 event is built. `kind` is checked here
// again (defence in depth): only 8 (pinch) and 5 (rotate) can be written to
// field 110.
func postTwoFingerGesture(kind: Int64, phase: Int64, amount: Double, at p: CGPoint) {
    guard kind == GESTURE_KIND_PINCH || kind == GESTURE_KIND_ROTATE else { return }
    guard amount.isFinite else { return }
    guard let e = CGEvent(source: evSrc),
          let type = CGEventType(rawValue: GESTURE_EVENT_TYPE),
          let fKind = CGEventField(rawValue: GESTURE_FIELD_KIND),
          let fAmount = CGEventField(rawValue: GESTURE_FIELD_AMOUNT),
          let fPhase = CGEventField(rawValue: GESTURE_FIELD_PHASE) else { return }
    e.type = type
    e.location = p
    e.setIntegerValueField(fKind, value: kind)
    e.setDoubleValueField(fAmount, value: amount)
    e.setIntegerValueField(fPhase, value: phase)
    e.post(tap: .cghidEventTap)
}

// Screen point of the two contacts' centroid (same convention as
// swipe3WarpPoint / pinch4WarpPoint).
func gesture2CentroidPoint(_ a: MTContact, _ b: MTContact) -> CGPoint? {
    guard let br = gBridge else { return nil }
    let cx = (Double(a.raw.0) + Double(b.raw.0)) / 2
    let cy = (Double(a.raw.1) + Double(b.raw.1)) / 2
    return br.toGlobal(x: Int(cx.rounded()), y: Int(cy.rounded()))
}

func gesture2Warp(to p: CGPoint) {
    CGWarpMouseCursorPosition(p)
    CGAssociateMouseAndMouseCursorPosition(1)
    lastPostedPos = p
    // Let the window server see the cursor move before the first event:
    // the destination is the view under the cursor (same idea as
    // postHotkeyAction's warp, which sleeps 50 ms).
    Thread.sleep(forTimeInterval: 0.02)
}

func pinch2Begin(dist: Double, a: MTContact, b: MTContact) {
    guard pinch2ActionsOn, !pinch2Stream.active, !pinch2Stream.closed else { return }
    guard gSession.stage == 2, let p = gesture2CentroidPoint(a, b) else { return }
    guard dist > 0, gSession.d0 > 0 else { return }
    gesture2Warp(to: p)
    postTwoFingerGesture(kind: GESTURE_KIND_PINCH, phase: GESTURE_PHASE_BEGIN,
                         amount: 0, at: p)
    let sinceBaseline = dist / gSession.d0
    pinch2Stream.active = true
    pinch2Stream.lastPoint = p
    pinch2Stream.lastDist = dist
    pinch2Stream.frames = 0
    pinch2Stream.total = sinceBaseline
    pinch2Stream.pendingFirst = sinceBaseline - 1   // accumulated (sent next tick)
    gSession.streamFired = true
    swipe3ActionLog("ACTION pinch2 begin")
}

func pinch2Change(dist: Double, at p: CGPoint) {
    guard pinch2Stream.active, pinch2Stream.lastDist > 0, dist > 0 else { return }
    let ratio = dist / pinch2Stream.lastDist
    let amount: Double
    if let first = pinch2Stream.pendingFirst {
        pinch2Stream.pendingFirst = nil
        amount = first * PINCH2_GAIN
    } else {
        amount = (ratio - 1) * PINCH2_GAIN
        pinch2Stream.total *= ratio
    }
    pinch2Stream.lastDist = dist
    pinch2Stream.lastPoint = p
    guard amount.isFinite, abs(amount) > 0.0000001 else { return }
    postTwoFingerGesture(kind: GESTURE_KIND_PINCH, phase: GESTURE_PHASE_CHANGE,
                         amount: amount, at: p)
    pinch2Stream.frames += 1
}

func pinch2End(reason: String) {
    guard pinch2Stream.active else { return }
    let p = pinch2Stream.lastPoint ?? CGPoint.zero
    postTwoFingerGesture(kind: GESTURE_KIND_PINCH, phase: GESTURE_PHASE_END,
                         amount: 0, at: p)
    swipe3ActionLog("ACTION pinch2 end frames=\(pinch2Stream.frames) total=\(String(format: "%.3f", pinch2Stream.total)) reason=\(reason)")
    pinch2Stream.active = false
    pinch2Stream.closed = true
    pinch2Stream.pendingFirst = nil
}

// AppKit's NSEvent.rotation is in degrees, positive = counter-clockwise.
// The device/raw axes have Y growing DOWNWARD (toGlobal maps Y straight into
// CG screen space), so a positive atan2 delta is CLOCKWISE on screen. Negate
// it so that "counter-clockwise is positive" holds as the spec assumes;
// --rotate2-invert flips it for the real receiver.
func rotate2Amount(_ deg: Double) -> Double {
    let s = rotate2Invert ? 1.0 : -1.0
    return deg * s * ROTATE2_GAIN
}

func rotate2Begin(at p: CGPoint) {
    guard rotate2ActionsOn, !rotate2Stream.active, !rotate2Stream.closed else { return }
    let amount = rotate2Amount(rotate2Stream.accumDeg)
    guard amount.isFinite else { return }
    gesture2Warp(to: p)
    postTwoFingerGesture(kind: GESTURE_KIND_ROTATE, phase: GESTURE_PHASE_BEGIN,
                         amount: 0, at: p)
    rotate2Stream.active = true
    rotate2Stream.lastPoint = p
    rotate2Stream.frames = 0
    rotate2Stream.totalDeg = 0
    gSession.streamFired = true
    swipe3ActionLog("ACTION rotate2 begin")
    // Same as pinch: the accumulation up to the start goes out at once.
    if abs(amount) > 0.0000001 {
        postTwoFingerGesture(kind: GESTURE_KIND_ROTATE, phase: GESTURE_PHASE_CHANGE,
                             amount: amount, at: p)
        rotate2Stream.frames = 1
        rotate2Stream.totalDeg = amount
    }
}

func rotate2Change(_ frameDeg: Double, at p: CGPoint) {
    guard rotate2Stream.active else { return }
    let amount = rotate2Amount(frameDeg)
    rotate2Stream.lastPoint = p
    guard amount.isFinite, abs(amount) > 0.0000001 else { return }
    postTwoFingerGesture(kind: GESTURE_KIND_ROTATE, phase: GESTURE_PHASE_CHANGE,
                         amount: amount, at: p)
    rotate2Stream.frames += 1
    rotate2Stream.totalDeg += amount
}

func rotate2End(reason: String) {
    guard rotate2Stream.active else { return }
    let p = rotate2Stream.lastPoint ?? CGPoint.zero
    postTwoFingerGesture(kind: GESTURE_KIND_ROTATE, phase: GESTURE_PHASE_END,
                         amount: 0, at: p)
    swipe3ActionLog("ACTION rotate2 end frames=\(rotate2Stream.frames) totaldeg=\(String(format: "%.2f", rotate2Stream.totalDeg)) reason=\(reason)")
    rotate2Stream.active = false
    rotate2Stream.closed = true
}

// Sole close point for every path that must not leave a stream open.
func gestureStreamEndAll(reason: String) {
    pinch2End(reason: reason)
    rotate2End(reason: reason)
}

// One frame of the stage-2 streams. Always called from gestureFrameTick
// after the classifiers. The two streams share the live contact check but
// start and end independently.
func gestureStreamTick2(now: Double) {
    if !gSession.active || gSession.stage != 2 {
        gestureStreamEndAll(reason: "stage-change")
        return
    }
    let fs = Array(gSession.fingers.prefix(2))
    guard fs.count == 2, let a = gestureLive(fs[0]), let b = gestureLive(fs[1]) else {
        gestureStreamEndAll(reason: "finger-up")
        return
    }
    guard let p = gesture2CentroidPoint(a, b) else {
        gestureStreamEndAll(reason: "no-bridge")
        return
    }
    let ax = Double(a.raw.0), ay = Double(a.raw.1)
    let bx = Double(b.raw.0), by = Double(b.raw.1)

    // ---- pinch: changes only; the start comes from gestureClassify2 ----
    if pinch2Stream.active {
        pinch2Change(dist: hypot(bx - ax, by - ay), at: p)
    }

    // ---- rotate: accumulate every frame, start at ROTATE2_START_DEG ----
    let theta = atan2(by - ay, bx - ax)
    let frameDeg = rotate2Stream.lastAngle.map { gestureAngleDelta(theta, $0) } ?? 0
    rotate2Stream.lastAngle = theta
    if rotate2Stream.active {
        rotate2Change(frameDeg, at: p)
    } else if !rotate2Stream.closed && rotate2ActionsOn {
        // Same safety as gestureClassify2: do not START a stream while a
        // 3rd/4th finger is still inside its landing window (a 4-finger
        // pinch landing must not leak a brief rotate2). Once started, the
        // stream keeps running until PROMOTE3 / release.
        if !gestureHasPendingUpgrade(now: now) {
            rotate2Stream.accumDeg += frameDeg
            if abs(rotate2Stream.accumDeg) >= ROTATE2_START_DEG {
                rotate2Begin(at: p)
            }
        }
    }
}

func gestureIsEstablished(_ c: MTContact, now: Double) -> Bool {
    c.frames >= PAIR_MIN_FRAMES && now - c.startT >= PAIR_MIN_PERSIST
}

// Spec §1: "the fingers so far are not classified yet". The existing
// tracker's two-finger branch cancels the single-finger contact (state
// .idle) as soon as the pair is established, and that sends nothing, so
// .idle is accepted here as "still unclassified" together with .pending.
// .scrolling/.dragging/.consumed/.edge* mean the primary already became
// an action and are rejected.
func gestureCanPromote() -> Bool {
    guard let b = gBridge else { return true }
    if b.dragArmed { return false }
    switch b.state {
    case .pending, .idle: return true
    default: return false
    }
}

// While a potential 3rd finger is still inside its landing window, do not
// freeze a 2-finger class yet: otherwise a fast 3-finger swipe would be
// eaten by the (much lower) 18-raw 2-finger threshold before the 3rd
// finger finishes its 3-frame/40ms qualification. This only delays the
// LOGGING; nothing is sent either way.
func gestureHasPendingUpgrade(now: Double) -> Bool {
    for c in gesturePresentNonPalm() {
        if gSession.fingers.contains(where: { $0.id == c.id && $0.startT == c.startT }) { continue }
        if c.startT - gSession.t1 <= LAND3_WINDOW && now - c.startT <= LAND3_WINDOW { return true }
    }
    return false
}

// Stage D3: a 3rd finger landing after the 300 ms landing window can
// still turn a 2-finger session into a 3-finger one, up to
// PROMOTE3_MAX_T from the first contact. tap2 is only confirmed when the
// session ends, so "not tap2 yet" is equivalent to both fingers still
// being down here.
func gestureCanPromote3(_ c: MTContact) -> Bool {
    guard gSession.stage == 2, gSession.fingers.count == 2,
          gSession.classLabel.isEmpty else { return false }
    guard c.startT - gSession.t1 <= PROMOTE3_MAX_T else { return false }
    let fs = Array(gSession.fingers.prefix(2))
    return fs.allSatisfy { gestureLive($0) != nil }
}

func gestureLogLand(_ f: GestureFinger) {
    let dt = Int(((f.startT - gSession.t1) * 1000).rounded())
    gestureLog("LAND n=\(gSession.fingers.count) t_k-t_1=\(dt) id=\(f.id) h=\(f.height) w=\(f.width)")
}

// Take the baseline for an N-finger stage. Called when the Nth finger is
// accepted (the same frame), before any classification runs.
func gestureStageChanged(now: Double, count n: Int) {
    gSession.stage = n
    gSession.baselineT = now
    gSession.pathLen = 0
    gSession.pathPrev = gestureCentroid(gSession.fingers)
    gSession.accC = (0, 0)
    gSession.prevPos = [:]
    gSession.basePos = [:]
    gSession.swipe3Samples = []
    for f in gSession.fingers {
        if let c = gestureLive(f) {
            let p = (Double(c.raw.0), Double(c.raw.1))
            gSession.prevPos[f.id] = p
            gSession.basePos[f.id] = p
        }
    }
    switch n {
    case 2:
        let fs = Array(gSession.fingers.prefix(2))
        if fs.count == 2, let a = gestureLive(fs[0]), let b = gestureLive(fs[1]) {
            gSession.d0 = hypot(Double(b.raw.0 - a.raw.0), Double(b.raw.1 - a.raw.1))
            gSession.theta0 = atan2(Double(b.raw.1 - a.raw.1), Double(b.raw.0 - a.raw.0))
        } else {
            gSession.d0 = 0
            gSession.theta0 = 0
        }
    case 4:
        // Stage E: a hold3 provisional (or anything else) left over from the
        // 3-finger stage does not describe this session any more.
        gSession.provisional = ""
        // Stage C2 §B: freeze the 4 IDs (and their positions) at the 4th
        // finger's baseline; R_ratio is the mean pairwise distance of the
        // still-live subset, divided by the same ID pairs' baseline mean.
        gSession.pinch4Base = [:]
        for f in gSession.fingers.prefix(4) {
            if let c = gestureLive(f) {
                gSession.pinch4Base[f.id] = (Double(c.raw.0), Double(c.raw.1))
            }
        }
    default:
        break
    }
}

func gestureClassify2(now: Double) {
    guard gSession.stage == 2, gSession.fingers.count >= 2 else { return }
    // Stage D3: a 2-finger class is provisional. It is logged once, but it
    // never freezes the session: a 3rd finger discards it and continues as
    // a 3-finger session. The final label is only in SESSION.
    guard gSession.provisional.isEmpty else { return }
    if gestureHasPendingUpgrade(now: now) { return }
    let fs = Array(gSession.fingers.prefix(2))
    guard let ca = gestureLive(fs[0]), let cb = gestureLive(fs[1]) else { return }
    let ax = Double(ca.raw.0), ay = Double(ca.raw.1)
    let bx = Double(cb.raw.0), by = Double(cb.raw.1)
    let cx = (ax + bx) / 2, cy = (ay + by) / 2
    if let pp = gSession.pathPrev {
        gSession.pathLen += hypot(cx - pp.0, cy - pp.1)
    }
    gSession.pathPrev = (cx, cy)
    // Δc: accumulate the average per-ID movement (design §1.1 fix 2 /
    // stage C2 §A). The raw centroid is only used for pathLen (tap2).
    gestureAccumulateMovement(fs)

    let d = hypot(bx - ax, by - ay)
    let theta = atan2(by - ay, bx - ax)
    let dth = gestureAngleDelta(theta, gSession.theta0)
    let dc = hypot(gSession.accC.0, gSession.accC.1)
    let dd = d - gSession.d0
    gSession.lastDC = dc; gSession.lastDD = dd; gSession.lastDTH = dth
    gSession.lastDX = gSession.accC.0; gSession.lastDY = gSession.accC.1

    let rotTrigger = d >= PAIR_MIN_DIST && abs(dth) >= ROT2_MIN_DEG
    let distTrigger = max(abs(dc), abs(dd)) >= DECIDE2
    guard rotTrigger || distTrigger else { return }

    // "Largest trigger": compare each quantity against its own threshold,
    // because raw and degrees are not directly comparable.
    let aTh = abs(dth) / ROT2_MIN_DEG
    let aC = abs(dc) / DECIDE2
    let aD = abs(dd) / DECIDE2
    let cls: String
    if aTh > aC && aTh > aD {
        cls = "rotate"
    } else if abs(dd) >= PINCH2_RATIO * abs(dc) {
        cls = "pinch"
    } else {
        cls = "pan"
    }
    gSession.provisional = cls
    let ratio = abs(dd) / max(abs(dc), 0.0001)
    let t = Int(((now - gSession.baselineT) * 1000).rounded())
    gestureLog("CLASS2 \(cls) dc=\(Int(dc.rounded())) dd=\(Int(dd.rounded())) dth=\(String(format: "%.1f", dth)) ratio=\(String(format: "%.2f", ratio)) D0=\(Int(gSession.d0.rounded())) t=\(t)")
    // Stage G: a confirmed pinch starts the gesture stream here (the
    // accumulated d/d0 goes out on the next tick as the first change).
    // A confirmed "rotate" does NOT start the pinch stream; rotate has its
    // own 12-deg stream that may already be running (G3: independent).
    if cls == "pinch" {
        pinch2Begin(dist: d, a: ca, b: cb)
    }
}

func gestureClassify3(now: Double) {
    guard gSession.stage == 3, gSession.fingers.count >= 3 else { return }
    let fs = Array(gSession.fingers.prefix(3))
    guard fs.contains(where: { gestureLive($0) != nil }) else { return }
    // Stage C2 §A: accumulated per-ID movement, never the raw centroid.
    // Stage D3: keep the frame's movement with its timestamp and judge the
    // swipe over the last SWIPE3_WINDOW seconds only.
    let mv = gestureAccumulateMovement(fs)
    gSession.swipe3Samples.append(Swipe3Sample(t: now, vx: mv.vx, vy: mv.vy, deltas: mv.deltas))
    let cutoff = now - SWIPE3_WINDOW
    gSession.swipe3Samples.removeAll { $0.t < cutoff }
    var dx = 0.0, dy = 0.0
    for s in gSession.swipe3Samples {
        dx += s.vx
        dy += s.vy
    }
    let dist = hypot(dx, dy)
    gSession.lastDX = dx; gSession.lastDY = dy
    let t = now - gSession.baselineT

    guard gSession.classLabel.isEmpty else { return }
    if dist >= SWIPE3_DIST {
        // Stage C2 §B: hold the swipe until SWIPE3_COMMIT_GATE has passed
        // since the first contact. A 4th finger landing inside the gate
        // upgrades the session to the 4-finger baseline instead of being
        // classified as ignored4. Stage D3 keeps this gate relative to the
        // first contact (it is a minimum age, not a window measurement).
        guard now - gSession.t1 >= SWIPE3_COMMIT_GATE else { return }
        var cls: String? = nil
        if abs(dy) >= SWIPE3_AXIS * abs(dx) {
            cls = dy < 0 ? "swipe-up" : "swipe-down"
        } else if abs(dx) >= SWIPE3_AXIS * abs(dy) {
            cls = dx < 0 ? "swipe-left" : "swipe-right"
        } else if dist >= SWIPE3_DIST * SWIPE3_AXIS {
            // Diagonal: wait for 1.5x, then take the nearer axis.
            if abs(dx) >= abs(dy) {
                cls = dx < 0 ? "swipe-left" : "swipe-right"
            } else {
                cls = dy < 0 ? "swipe-up" : "swipe-down"
            }
        }
        if let cls = cls {
            // Stage C2 §A: at least 2 of the 3 fingers must have moved the
            // agreement distance in (roughly) the accumulated direction.
            guard gestureSwipe3Consensus(fs, dir: (dx, dy)) else { return }
            gSession.classLabel = cls
            gestureLog("CLASS3 \(cls) dx=\(Int(dx.rounded())) dy=\(Int(dy.rounded())) t=\(Int((t * 1000).rounded()))")
            // Stage D1: send the hotkey at the commit instant (do not wait
            // for the fingers to lift). classLabel is now frozen, so this
            // can only run once per session; SWIPE3_COOLDOWN covers a new
            // session starting too soon.
            swipe3Fire(cls: cls, dist: dist, now: now)
        }
    } else if t >= HOLD3_SEC {
        // Stage D3: holding still is only a provisional label. It is
        // logged once, but it never freezes the session: a later stroke
        // still becomes swipe-*, because movement beats stillness. If
        // nothing moves before the release, SESSION reports hold3.
        if gSession.provisional.isEmpty {
            gSession.provisional = "hold3"
            gestureLog("CLASS3 hold3 dx=\(Int(dx.rounded())) dy=\(Int(dy.rounded())) t=\(Int((t * 1000).rounded()))")
        }
    }
}

func gestureClassify4(now: Double) {
    guard gSession.stage == 4, gSession.fingers.count >= 4 else { return }
    let fs = Array(gSession.fingers.prefix(4))
    // Stage C2 §A: accumulated per-ID movement (also for drag4).
    gestureAccumulateMovement(fs)

    // Stage C2 §B: only the IDs still present from the frozen 4-finger set
    // count. R_ratio uses the mean pairwise distance of the same ID pairs.
    var cur: [Int: (Double, Double)] = [:]
    for f in fs {
        if let c = gestureLive(f) { cur[f.id] = (Double(c.raw.0), Double(c.raw.1)) }
    }
    guard cur.count >= 3 else { return }   // fewer than 3 IDs: stop judging
    var base: [Int: (Double, Double)] = [:]
    for (id, p) in gSession.pinch4Base where cur[id] != nil { base[id] = p }
    let curMean = gesturePairMean(cur).mean
    let baseMean = gesturePairMean(base).mean
    let rr = baseMean > 0 ? curMean / baseMean : 0
    let dx = gSession.accC.0
    let dy = gSession.accC.1
    gSession.lastRR = rr; gSession.lastDX = dx; gSession.lastDY = dy
    let t = now - gSession.baselineT

    guard gSession.classLabel.isEmpty else { return }
    // Stage E: nothing is final for 4 fingers until PINCH4_COMMIT_GATE has
    // passed since the 4-finger baseline, so a pinch cannot fire on the
    // landing frame. The pinch thresholds keep priority over drag4.
    guard t >= PINCH4_COMMIT_GATE else { return }
    if baseMean > 0 && rr <= PINCH_IN_RATIO {
        gSession.classLabel = "pinch-in"
        gestureLog("CLASS4 pinch-in R_ratio=\(String(format: "%.2f", rr)) t=\(Int((t * 1000).rounded()))")
        pinch4Fire(cls: "pinch-in", rr: rr, now: now)
    } else if baseMean > 0 && rr >= PINCH_OUT_RATIO {
        gSession.classLabel = "pinch-out"
        gestureLog("CLASS4 pinch-out R_ratio=\(String(format: "%.2f", rr)) t=\(Int((t * 1000).rounded()))")
        pinch4Fire(cls: "pinch-out", rr: rr, now: now)
    } else if hypot(dx, dy) >= SWIPE3_DIST && now - gSession.t1 >= DRAG4_HOLD_SEC {
        // Stage E: drag4 is only PROVISIONAL (there is no official 4-finger
        // drag). It is logged once and never sets classLabel, so a pinch
        // crossing either threshold later in the same session still wins;
        // if the session ends without a crossing, SESSION reports
        // class=drag4 from `provisional` (record only, nothing is sent).
        if gSession.provisional.isEmpty {
            gSession.provisional = "drag4"
            gestureLog("CLASS4 drag4 R_ratio=\(String(format: "%.2f", rr)) t=\(Int((t * 1000).rounded()))")
        }
    }
}

// A 4th finger after a 3-finger swipe was already classified: ignored4.
// No baseline is taken here, so R_ratio is reported as 1.00 by definition.
func gestureLogClass4Ignored(now: Double) {
    let fs = Array(gSession.fingers.prefix(4))
    guard fs.count >= 4, gestureCentroid(fs) != nil else { return }
    gSession.lastRR = 1.0
    let t = Int(((now - gSession.baselineT) * 1000).rounded())
    gestureLog("CLASS4 ignored4 R_ratio=1.00 t=\(t)")
}

// Stage D2: keep measuring R_ratio across the whole 4-finger session.
// Only frames where all four baseline IDs are still live are used, so the
// final sample is the shape just before the first lift (R_end), and min/
// max are not distorted by the shrinking subset.
func gestureTrackR4() {
    guard gSession.stage >= 4, gSession.pinch4Base.count == 4 else { return }
    let fs = Array(gSession.fingers.prefix(4))
    guard fs.count == 4 else { return }
    var cur: [Int: (Double, Double)] = [:]
    for f in fs {
        if let c = gestureLive(f) { cur[f.id] = (Double(c.raw.0), Double(c.raw.1)) }
    }
    guard cur.count == 4 else { return }
    var base: [Int: (Double, Double)] = [:]
    for (id, p) in gSession.pinch4Base where cur[id] != nil { base[id] = p }
    guard base.count == 4 else { return }
    let baseMean = gesturePairMean(base).mean
    guard baseMean > 0 else { return }
    let rr = gesturePairMean(cur).mean / baseMean
    gSession.r4Min = min(gSession.r4Min, rr)
    gSession.r4Max = max(gSession.r4Max, rr)
    gSession.r4End = rr
    gSession.r4Samples += 1
}

func gestureFrameTick(now: Double) {
    guard gestureEngineActive else { return }
    let present = gesturePresentNonPalm()
    if present.isEmpty {
        // allUp() normally ends the session immediately; this fallback
        // covers a lingering palm contact keeping `contacts` non-empty.
        if gSession.active && now - gSession.lastNonPalmT > 0.120 {
            gestureSessionEnd(now: now)
        }
        return
    }
    // A long gap (panel sleep / replug) must not merge two touches into
    // one session: close the stale one first.
    if gSession.active && now - gSession.lastNonPalmT > 0.500 {
        gestureSessionEnd(now: gSession.lastNonPalmT)
    }
    gSession.lastNonPalmT = now

    if !gSession.active {
        let first = present.min { $0.startT < $1.startT }!
        // Stage G: defensive close before a new session replaces the old
        // state (a properly ended session has no open stream by now).
        gestureStreamEndAll(reason: "new-session")
        gestureStreamReset()
        gSession = GestureSession()
        gSession.active = true
        gSession.t1 = first.startT
        gSession.lastNonPalmT = now
    }
    gSession.peak = max(gSession.peak, min(present.count, GEST_MAX_CONTACTS))

    // Accept fingers in arrival order (spec §1: 3 frames + 40 ms, window
    // from the first contact, palms excluded).
    let ordered = present.sorted { $0.startT < $1.startT }
    for c in ordered {
        if gSession.fingers.contains(where: { $0.id == c.id && $0.startT == c.startT }) { continue }
        guard gestureIsEstablished(c, now: now) else { continue }
        let n = gSession.fingers.count + 1
        if n > GEST_MAX_CONTACTS { break }
        let window: Double
        switch n {
        case 2: window = PAIR_WINDOW
        case 3: window = LAND3_WINDOW
        case 4: window = LAND4_WINDOW
        default: window = LAND4_WINDOW
        }
        if n > 1 {
            // Stage D3: a 3rd finger may still upgrade a 2-finger session
            // even outside the 300 ms landing window, up to PROMOTE3_MAX_T
            // from the first contact (the 2-finger class was provisional).
            let inLanding = c.startT - gSession.t1 <= window
            let promote3 = (n == 3) && gestureCanPromote3(c)
            guard inLanding || promote3 else { continue }
            if n >= 4 && !gSession.classLabel.isEmpty {
                let f = GestureFinger(id: c.id, startT: c.startT, landedT: now,
                                      height: c.height, width: c.width,
                                      landingPos: (Double(c.startRaw.0), Double(c.startRaw.1)),
                                      maxMove: 0)
                gSession.fingers.append(f)
                gestureLogLand(f)
                // Stage E: "ignored4" means "a 4th finger after a 3-finger
                // swipe was already confirmed". A 5th finger arriving after
                // a confirmed pinch4 (stage 4) is not that case, so only a
                // session whose label came from stage 3 logs it.
                if n == 4 && gSession.stage == 3 { gestureLogClass4Ignored(now: now) }
                continue
            }
            guard gSession.classLabel.isEmpty, gestureCanPromote() else { continue }
        }
        let f = GestureFinger(id: c.id, startT: c.startT, landedT: now,
                              height: c.height, width: c.width,
                              landingPos: (Double(c.startRaw.0), Double(c.startRaw.1)),
                              maxMove: 0)
        gSession.fingers.append(f)
        gestureLogLand(f)
        if n == 3 && gSession.stage == 2 {
            // Stage G: close any pinch2 / rotate2 stream BEFORE the 3-finger
            // baseline is taken, so a swipe3 hotkey (committed later in
            // gestureClassify3) can never run with a gesture stream open.
            gestureStreamEndAll(reason: "promote3")
            // Stage D3: the 2-finger class was provisional; the 3rd finger
            // takes over. gestureStageChanged below rebuilds the baseline
            // (baselineT, accC, prevPos, basePos, swipe3Samples) at this
            // instant.
            if !gSession.provisional.isEmpty {
                let dt = Int(((c.startT - gSession.t1) * 1000).rounded())
                gestureLog("PROMOTE3 stage2->3 discarded=\(gSession.provisional) t3-t1=\(dt)")
                gSession.provisional = ""
            }
        }
        gestureStageChanged(now: now, count: n)
        // Stage D1 exclusivity: from the 2nd accepted finger on, this is a
        // multi-finger session and the single-finger path must stay silent
        // for the rest of the sequence (including its release click).
        if n >= 2 {
            gBridge?.suppressSingleFingerForMulti(reason: "gesture n=\(n)")
        }
    }

    // Stage C2 §A: track how far each finger has strayed from where it
    // landed (tap3 uses the per-finger maximum, not the centroid path).
    for i in gSession.fingers.indices {
        guard let c = gestureLive(gSession.fingers[i]) else { continue }
        let d = hypot(Double(c.raw.0) - gSession.fingers[i].landingPos.0,
                      Double(c.raw.1) - gSession.fingers[i].landingPos.1)
        if d > gSession.fingers[i].maxMove { gSession.fingers[i].maxMove = d }
    }

    if gSession.classLabel.isEmpty {
        switch gSession.stage {
        case 2: gestureClassify2(now: now)
        case 3: gestureClassify3(now: now)
        case 4: gestureClassify4(now: now)
        default: break
        }
    }
    // Stage G: the 2-finger streams (frame changes; starts come from the
    // classifier / the 12-deg threshold inside the tick). Runs after the
    // classifiers so a CLASS2 pinch begins on this same frame.
    gestureStreamTick2(now: now)
    // Stage D2: record only, runs after classification so the pinch
    // thresholds are unaffected.
    gestureTrackR4()
}

struct GestureStepRecord {
    var cls: String
    var land2: Double?
    var land3: Double?
    var land4: Double?
    var dx: Double?
    var dy: Double?
    var dth: Double?
    var rRatio: Double?
    var shapes: [(h: Int, w: Int)]
}

func gestureSessionEnd(now: Double) {
    // Stage G: every session end (all-up, stale gap, watchdog, guided-step
    // timer) must close an open gesture stream, even if the session state
    // is already inactive. This runs before the guard on purpose.
    gestureStreamEndAll(reason: "session-end")
    guard gestureEngineActive, gSession.active else { return }
    var s = gSession
    let dur = now - s.t1

    if s.classLabel.isEmpty {
        // tap2 / tap3: no trigger, short, small travel (spec §2).
        // Stage D3: a provisional movement class (pinch/pan) or hold3 means
        // this was not a tap; the provisional value becomes the SESSION
        // class below instead.
        if s.peak == 2 && s.fingers.count == 2 && s.stage == 2
            && s.provisional.isEmpty
            && (now - s.baselineT) < TAP2_MAX_SEC && s.pathLen < TAP2_MAX_MOVE {
            s.classLabel = "tap2"
            let ratio = abs(s.lastDD) / max(abs(s.lastDC), 0.0001)
            gestureLog("CLASS2 tap2 dc=\(Int(s.lastDC.rounded())) dd=\(Int(s.lastDD.rounded())) dth=\(String(format: "%.1f", s.lastDTH)) ratio=\(String(format: "%.2f", ratio)) D0=\(Int(s.d0.rounded())) t=\(Int(((now - s.baselineT) * 1000).rounded()))")
        } else if s.peak == 3 && s.fingers.count == 3 && s.stage == 3
            && s.provisional.isEmpty
            && (now - s.baselineT) < HOLD3_SEC
            && s.fingers.prefix(3).allSatisfy({ $0.maxMove < TAP3_MAX_MOVE }) {
            // Stage C2 §A: per-finger travel from the landing position
            // (30 raw), not the centroid path. HOLD3_SEC = 0.35 s.
            s.classLabel = "tap3"
            gestureLog("CLASS3 tap3 dx=\(Int(s.lastDX.rounded())) dy=\(Int(s.lastDY.rounded())) t=\(Int(((now - s.baselineT) * 1000).rounded()))")
        }
    }

    // A fast 4-finger pinch can end before any frame past the commit gate saw the
    // threshold crossed (R_max 1.4-1.8 with class=none in the 2026-10-31 log).
    // Decide at release from the last full-hand sample (R_end).
    if s.classLabel.isEmpty && s.stage == 4 && s.peak >= 4 && s.r4Samples > 0 {
        var late: String? = nil
        if s.r4End <= PINCH_IN_RATIO { late = "pinch-in" }
        else if s.r4End >= PINCH_OUT_RATIO { late = "pinch-out" }
        if let c = late {
            gSession.classLabel = c
            s.classLabel = c
            gestureLog("CLASS4 \(c) R_ratio=\(String(format: "%.2f", s.r4End)) t=\(Int(((now - s.baselineT) * 1000).rounded())) at-release")
            pinch4Fire(cls: c, rr: s.r4End, now: now)
        }
    }

    // Stage D3: classLabel is the final label. If it is still empty, a
    // provisional label (hold3, or a 2-finger pinch/pan) is what SESSION
    // reports -- this keeps the old log shape for held sessions.
    let cls = !s.classLabel.isEmpty ? s.classLabel
        : (s.provisional.isEmpty ? "none" : s.provisional)
    let l2: Double? = s.fingers.count >= 2 ? (s.fingers[1].startT - s.t1) * 1000 : nil
    let l3: Double? = s.fingers.count >= 3 ? (s.fingers[2].startT - s.t1) * 1000 : nil
    let l4: Double? = s.fingers.count >= 4 ? (s.fingers[3].startT - s.t1) * 1000 : nil
    let l2s = l2.map { String(Int($0.rounded())) } ?? "0"
    let l3s = l3.map { String(Int($0.rounded())) } ?? "0"
    let l4s = l4.map { String(Int($0.rounded())) } ?? "0"
    // Stage D2: whole-session R_ratio range for 4-finger sessions only.
    var r4s = ""
    if s.r4Samples > 0 {
        r4s = " R_min=\(String(format: "%.3f", s.r4Min)) R_max=\(String(format: "%.3f", s.r4Max)) R_end=\(String(format: "%.3f", s.r4End))"
    }
    gestureLog("SESSION peak=\(s.peak) durMs=\(Int((dur * 1000).rounded())) class=\(cls) landing=[\(l2s), \(l3s), \(l4s)]\(r4s)")

    if gStepPhase == "run", gStepIndex >= 0, gStepIndex < gStepRecords.count {
        let rec = GestureStepRecord(
            cls: cls,
            land2: l2, land3: l3, land4: l4,
            dx: s.stage >= 2 ? s.lastDX : nil,
            dy: s.stage >= 2 ? s.lastDY : nil,
            dth: s.stage == 2 ? s.lastDTH : nil,
            rRatio: s.stage == 4 ? s.lastRR : nil,
            shapes: s.fingers.map { (h: $0.height, w: $0.width) })
        gStepRecords[gStepIndex].append(rec)
    }
    gSession = GestureSession()
    // Stage G: the session (and its stream IDs / accumulators) is over.
    gestureStreamReset()
}

// ---- guided gesture test (--mt-log-gestures --mt-probe-steps) ----
// Same passive panel as --mt-probe-steps: 5 s prep + 20 s per step,
// label only on JAPANNEXT (the screen whose frame origin.x < 0), click
// through. No device writes.
struct GestureStepDef {
    let name: String
    let hint: String
    let expected: [String]   // accepted answers for the accuracy column
    var accuracyNote: String? = nil  // non-nil: not scored; this note replaces the accuracy
}

let gestureStepDefs: [GestureStepDef] = [
    GestureStepDef(name: "swipe3_up", hint: "3本指で上へスワイプ（素早く）を繰り返す", expected: ["swipe-up"]),
    GestureStepDef(name: "swipe3_down", hint: "3本指で下へスワイプを繰り返す", expected: ["swipe-down"]),
    GestureStepDef(name: "swipe3_left", hint: "3本指で左へスワイプを繰り返す", expected: ["swipe-left"]),
    GestureStepDef(name: "swipe3_right", hint: "3本指で右へスワイプを繰り返す", expected: ["swipe-right"]),
    // Stage D3: the natural "place, pause, then swipe" motion that hold3
    // used to freeze. Placed after the four directions, before "slow".
    GestureStepDef(name: "swipe3_hold_up", hint: "3本指を置いて、1秒ほど静止してから、上へ払う", expected: ["swipe-up"]),
    GestureStepDef(name: "swipe3_hold_down", hint: "3本指を置いて、1秒ほど静止してから、下へ払う", expected: ["swipe-down"]),
    // "slow" has no single correct direction; any of the four swipes counts.
    GestureStepDef(name: "swipe3_slow", hint: "3本指で、ゆっくり上下左右へスワイプ", expected: ["swipe-up", "swipe-down", "swipe-left", "swipe-right"]),
    GestureStepDef(name: "tap3", hint: "3本指でタップを繰り返す", expected: ["tap3"]),
    GestureStepDef(name: "pinch4_in", hint: "親指＋3本指で、内側へピンチを繰り返す", expected: ["pinch-in"]),
    GestureStepDef(name: "pinch4_out", hint: "親指＋3本指で、外側へ広げるのを繰り返す", expected: ["pinch-out"]),
    GestureStepDef(name: "pan2", hint: "2本指で、平行に動かす（スクロールの動き）を繰り返す", expected: ["pan"]),
    GestureStepDef(name: "pinch2", hint: "2本指で、ピンチ（開く・閉じる）を繰り返す", expected: ["pinch"]),
    GestureStepDef(name: "rotate2", hint: "2本指を、互いに回すのを繰り返す", expected: ["rotate"], accuracyNote: "v1 対象外（集計から除外）"),
    GestureStepDef(name: "tap2", hint: "2本指タップを繰り返す", expected: ["tap2"]),
    // Stage C2 §3 / B4: double-tap-to-open, to widen the TAPGAP sample.
    // Nothing is classified here; the TAPGAP lines go to TouchBridge.log.
    GestureStepDef(name: "dtap_open", hint: "同じアイコンやファイルを、普段のテンポで、ダブルタップして開く（30 回）", expected: [], accuracyNote: "記録のみ（TAPGAP）・正解率の対象外"),
]

var gStepRecords: [[GestureStepRecord]] = []
var gStepIndex = -1
var gStepPhase = ""
var gStepPhaseEnd = Date()
var gStepTimer: Timer? = nil
var gStepPanel: NSPanel? = nil
var gStepLabel: NSTextField? = nil

func startGestureSteps() {
    gStepRecords = gestureStepDefs.map { _ in [] }
    // Strictly JAPANNEXT only (frame origin.x < 0). No fallback to the
    // main display: the rule is "label on JAPANNEXT only".
    let scr = NSScreen.screens.first(where: { $0.frame.origin.x < 0 })
    if let s = scr {
        let f = s.frame
        let w: CGFloat = 820, h: CGFloat = 140
        let rect = NSRect(x: f.midX - w / 2, y: f.midY - h / 2, width: w, height: h)
        let p = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.backgroundColor = NSColor.black.withAlphaComponent(0.8)
        p.level = .screenSaver
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .stationary]
        let tf = NSTextField(frame: NSRect(x: 10, y: 10, width: w - 20, height: h - 20))
        tf.stringValue = "準備中…"
        tf.font = NSFont.systemFont(ofSize: 36, weight: .bold)
        tf.textColor = .white
        tf.alignment = .center
        tf.isBezeled = false
        tf.drawsBackground = false
        tf.isEditable = false
        tf.lineBreakMode = .byTruncatingTail
        p.contentView?.addSubview(tf)
        gStepLabel = tf
        p.orderFrontRegardless()
        gStepPanel = p
    } else {
        logLine("GTEST WARN JAPANNEXT (origin.x < 0) not found; panel skipped, recording continues")
    }
    gestureWriteOnly("\n=== GTEST run \(logDateFmt.string(from: Date())) ===\n")
    gStepIndex = 0
    gStepPhase = "prep"
    gStepPhaseEnd = Date().addingTimeInterval(5)
    gestureLog("GTEST armed: \(gestureStepDefs.count) steps x (5s prep + 20s run)")
    gStepTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in gestureStepsTick() }
}

func gestureStepsTick() {
    guard gStepIndex >= 0, gStepIndex < gestureStepDefs.count else { return }
    let now = Date()
    let remain = max(0, Int(gStepPhaseEnd.timeIntervalSince(now).rounded(.up)))
    if gStepPhase == "prep" {
        gStepLabel?.stringValue = wrapLabel20("次: \(gestureStepDefs[gStepIndex].hint)（\(remain)）")
        if now >= gStepPhaseEnd {
            gStepPhase = "run"
            gStepPhaseEnd = now.addingTimeInterval(20)
            gestureLog("GTEST STEP \(gestureStepDefs[gStepIndex].name) start")
        }
    } else if gStepPhase == "run" {
        gStepLabel?.stringValue = wrapLabel20("\(gestureStepDefs[gStepIndex].hint)（残り \(remain) 秒）")
        if now >= gStepPhaseEnd {
            gestureSessionEnd(now: uptimeNow())
            let n = gStepRecords[gStepIndex].count
            gestureLog("GTEST STEP \(gestureStepDefs[gStepIndex].name) end sessions=\(n)")
            gStepIndex += 1
            if gStepIndex >= gestureStepDefs.count {
                finishGestureSteps()
            } else {
                gStepPhase = "prep"
                gStepPhaseEnd = now.addingTimeInterval(5)
            }
        }
    }
}

func gMedP90(_ a: [Double]) -> String {
    guard !a.isEmpty else { return "n=0" }
    let s = a.sorted()
    let med = s[s.count / 2]
    let idx = max(0, min(s.count - 1, Int(ceil(Double(s.count) * 0.9)) - 1))
    return "n=\(a.count) med=\(Int(med.rounded())) p90=\(Int(s[idx].rounded()))"
}

func gMinMedMax(_ a: [Double], digits: Int) -> String {
    guard !a.isEmpty else { return "n=0" }
    let s = a.sorted()
    let f = "%.\(digits)f"
    return "n=\(a.count) min=" + String(format: f, s.first!)
        + " med=" + String(format: f, s[s.count / 2])
        + " max=" + String(format: f, s.last!)
}

func gIntStat(_ a: [Int]) -> String {
    guard !a.isEmpty else { return "n=0" }
    let s = a.sorted()
    return "n=\(a.count) med=\(s[s.count / 2])"
}

func gestureSummaryText() -> String {
    var out = "\n=== GESTURE STEP SUMMARY \(logDateFmt.string(from: Date())) ===\n"
    for (i, def) in gestureStepDefs.enumerated() {
        let recs = gStepRecords[i]
        out += "\n== \(def.name) ==\n"
        if let note = def.accuracyNote {
            // Stage C2 §D: rotate2 stays recorded, but is not scored (v1
            // does not include rotation). dtap_open is log-only.
            out += "expected=\(def.expected.joined(separator: "/")) sessions=\(recs.count) accuracy: \(note)\n"
        } else {
            let correct = recs.filter { def.expected.contains($0.cls) }.count
            let acc = recs.isEmpty ? 0 : Double(correct) / Double(recs.count) * 100
            out += "expected=\(def.expected.joined(separator: "/")) sessions=\(recs.count) correct=\(correct) accuracy=\(String(format: "%.1f", acc))%\n"
        }
        var counts: [String: Int] = [:]
        for r in recs { counts[r.cls, default: 0] += 1 }
        out += "classes: " + (counts.isEmpty ? "-" : counts.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " ")) + "\n"
        out += "landing t2-t1: \(gMedP90(recs.compactMap { $0.land2 })) | t3-t1: \(gMedP90(recs.compactMap { $0.land3 })) | t4-t1: \(gMedP90(recs.compactMap { $0.land4 }))\n"
        out += "dx: \(gMinMedMax(recs.compactMap { $0.dx }, digits: 0))  dy: \(gMinMedMax(recs.compactMap { $0.dy }, digits: 0))\n"
        out += "dth: \(gMinMedMax(recs.compactMap { $0.dth }, digits: 1))  R_ratio: \(gMinMedMax(recs.compactMap { $0.rRatio }, digits: 2))\n"
        // Thumb heuristic: of the >=4-finger sessions, the finger with the
        // largest Height (ties: largest Width) is treated as the thumb.
        var th: [Int] = [], tw: [Int] = [], oh: [Int] = [], ow: [Int] = []
        for r in recs where r.shapes.count >= 4 {
            var bi = 0
            for j in 0..<r.shapes.count {
                if r.shapes[j].h > r.shapes[bi].h
                    || (r.shapes[j].h == r.shapes[bi].h && r.shapes[j].w > r.shapes[bi].w) { bi = j }
            }
            th.append(r.shapes[bi].h); tw.append(r.shapes[bi].w)
            for j in 0..<r.shapes.count where j != bi {
                oh.append(r.shapes[j].h); ow.append(r.shapes[j].w)
            }
        }
        out += "thumb h: \(gIntStat(th)) w: \(gIntStat(tw)) | others h: \(gIntStat(oh)) w: \(gIntStat(ow))\n"
    }
    return out
}

func finishGestureSteps() {
    gStepPhase = "done"
    gStepTimer?.invalidate()
    gStepPanel?.orderOut(nil)
    gestureWriteOnly(gestureSummaryText())
    logLine("GTEST summary -> logs/mt_gestures.log")
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { NSApp.terminate(nil) }
}

// MARK: - Steps probe (--mt-probe-steps)
// Guided, PASSIVE probe (Claude's request 2026-10-30, probes A and B):
// 8 labeled steps x (5s prep + 10s run). Records per-ID counts, raw
// bytes for ID 9 / ID 7 (<=200 per step), ID 7 button transitions /
// max coordinate jump / ranges, and parses ID 9 as a boot keyboard.
// NO device writes in this mode; connect-time Feature GETs follow --feature-trigger (the steps logic itself issues none). The engine's own
// report processing is suppressed (reportCallback returns early);
// seize stays in place so nothing reaches the OS.
struct StepData {
    var counts: [Int: Int] = [:]
    var raw9: [(Int, [UInt8])] = []
    var raw7: [(Int, [UInt8])] = []
    var btnTransitions = 0
    var lastBtn: Int? = nil
    var maxJump = 0.0
    var lastPoint: (Double, Double)? = nil
    var minX = Int.max; var maxX = Int.min; var minY = Int.max; var maxY = Int.min
}
let stepDefs: [(String, String)] = [
    ("idle", "触らない"),
    ("one_finger_drag", "1本指でゆっくりなぞる"),
    ("two_finger_tap", "2本指タップ ×3回"),
    ("pinch_open", "ピンチ開き ×3回"),
    ("pinch_close", "ピンチ閉じ ×3回"),
    ("two_finger_scroll_up_down", "2本指で上下スワイプ"),
    ("three_finger_tap", "3本指タップ ×3回"),
    ("three_finger_swipe", "3本指で左右スワイプ"),
]
var stepDataList: [StepData] = []
var stepIndex = -1
var stepPhase = ""
var stepPhaseEnd = Date()
var stepStartTime = Date()
var stepsTimer: Timer? = nil
var stepPanel: NSPanel? = nil
var stepLabel: NSTextField? = nil

// Wrap a guide label at 20 characters per line (user request).
func wrapLabel20(_ s: String) -> String {
    var out = ""
    var col = 0
    for ch in s {
        if col >= 20 { out.append("\n"); col = 0 }
        out.append(ch)
        col += 1
    }
    return out
}

func stepsRecord(id: UInt32, report: UnsafeMutablePointer<UInt8>, reportLength: CFIndex) {
    guard stepPhase == "run", stepIndex >= 0, stepIndex < stepDataList.count else { return }
    let n = min(reportLength, 512)
    let bytes = n > 0 ? [UInt8](UnsafeBufferPointer(start: report, count: n)) : []
    let ms = Int(Date().timeIntervalSince(stepStartTime) * 1000)
    var d = stepDataList[stepIndex]
    d.counts[Int(id), default: 0] += 1
    if id == 9 && d.raw9.count < 200 { d.raw9.append((ms, bytes)) }
    if id == 7 {
        if d.raw7.count < 200 { d.raw7.append((ms, bytes)) }
        if bytes.count >= 6 {
            let btn = Int(bytes[1] & 1)
            if let lb = d.lastBtn, lb != btn { d.btnTransitions += 1 }
            d.lastBtn = btn
            let x = Int(bytes[2]) | (Int(bytes[3]) << 8)
            let y = Int(bytes[4]) | (Int(bytes[5]) << 8)
            d.minX = min(d.minX, x); d.maxX = max(d.maxX, x)
            d.minY = min(d.minY, y); d.maxY = max(d.maxY, y)
            if let lp = d.lastPoint {
                let dx = Double(x) - lp.0, dy = Double(y) - lp.1
                d.maxJump = max(d.maxJump, (dx * dx + dy * dy).squareRoot())
            }
            d.lastPoint = (Double(x), Double(y))
        }
    }
    stepDataList[stepIndex] = d
}


// MARK: - Raw frames probe (--mt-probe-raw)
// Same guided frame as --mt-probe-steps, but stores FULL ID 1 frames
// (116 bytes) plus decoded slot data, to settle the bit layout, slot
// stability, Contact ID assignment and Width/Height distributions.
// (Claude's request 2026-10-30; frame size corrected to the measured
// 116 bytes -- the request text assumed 76 from the old decode.)
let rawStepDefs: [(String, String)] = [
    ("one_finger_slow", "1本指でゆっくり斜めに横切る"),
    ("corners_center", "四隅と中央をタップ（間に1秒）"),
    ("two_lift_left_first", "2本指2秒→左だけ離す→2秒→離す"),
    ("two_lift_right_first", "2本指2秒→右だけ離す→2秒→離す"),
    ("two_pinch_slow", "2本指でゆっくり開く→閉じる"),
    ("two_same_direction", "2本指そろえて下へスワイプ"),
    ("three_hold", "3本指3秒→1本ずつ離す"),
    ("palm", "手のひらの側面を3秒つける"),
]
var activeStepDefs: [(String, String)] = []
struct RawStepData {
    var counts: [Int: Int] = [:]
    var frames: [(Int, [UInt8])] = []
    var b0BySlot: [Int: Set<UInt8>] = [:]
    var slotsByB0: [UInt8: Set<Int>] = [:]
    var widths: [Int] = []
    var heights: [Int] = []
    var mismatches = 0
    var overCount = 0
}
var rawDataList: [RawStepData] = []

func rawRecord(id: UInt32, report: UnsafeMutablePointer<UInt8>, reportLength: CFIndex) {
    guard stepPhase == "run", stepIndex >= 0, stepIndex < rawDataList.count else { return }
    var d = rawDataList[stepIndex]
    d.counts[Int(id), default: 0] += 1
    if id == 1 {
        let n = min(reportLength, 128)
        let bytes = n > 0 ? [UInt8](UnsafeBufferPointer(start: report, count: n)) : []
        let ms = Int(Date().timeIntervalSince(stepStartTime) * 1000)
        if d.frames.count < 400 { d.frames.append((ms, bytes)) }
        if bytes.count >= 116 {
            let cnt = Int(bytes[115])
            if cnt > 10 { d.overCount += 1 }
            var tipCount = 0
            for i in 0..<10 {
                let off = 1 + i * 11
                let b0 = bytes[off]
                if b0 & 1 == 1 {
                    tipCount += 1
                    d.b0BySlot[i, default: []].insert(b0)
                    d.slotsByB0[b0, default: []].insert(i)
                    d.widths.append(Int(bytes[off + 1]))
                    d.heights.append(Int(bytes[off + 2]))
                }
            }
            if tipCount != cnt { d.mismatches += 1 }
        }
    }
    rawDataList[stepIndex] = d
}

func finishRaw() {
    func stat(_ a: [Int]) -> String {
        a.isEmpty ? "-" : "min=\(a.min()!) max=\(a.max()!) med=\(a.sorted()[a.count / 2])"
    }
    var out = "MT PROBE RAW \(Date())\n"
    for (i, def) in activeStepDefs.enumerated() {
        let d = rawDataList[i]
        let b0set = Set(d.b0BySlot.values.flatMap { $0 }).sorted().map { "0x" + String($0, radix: 16) }.joined(separator: ",")
        let line = "STEP \(def.0): frames=\(d.frames.count) counts=\(d.counts) b0={\(b0set)} w[\(stat(d.widths))] h[\(stat(d.heights))] mismatch=\(d.mismatches) over10=\(d.overCount)"
        logLine("RAW SUMMARY \(line)")
        out += "\n== \(def.0) ==\n\(line)\n"
        out += "b0 by slot: " + d.b0BySlot.map { "slot\($0.key):" + $0.value.sorted().map { "0x" + String($0, radix: 16) }.joined(separator: ",") }.sorted().joined(separator: " | ") + "\n"
        out += "slots by b0: " + d.slotsByB0.map { "0x" + String($0.key, radix: 16) + ":" + "\($0.value.sorted())" }.sorted().joined(separator: " | ") + "\n"
        for (ms, b) in d.frames {
            var dec: [String] = []
            if b.count >= 116 {
                for s in 0..<10 {
                    let off = 1 + s * 11
                    if b[off] & 1 == 1 {
                        let x = Int(b[off + 3]) | (Int(b[off + 4]) << 8)
                        let y = Int(b[off + 7]) | (Int(b[off + 8]) << 8)
                        dec.append("slot\(s):b0=0x\(String(b[off], radix: 16)) w=\(b[off + 1]) h=\(b[off + 2]) x=\(x) y=\(y)")
                    }
                }
                let scan = Int(b[111]) | (Int(b[112]) << 8) | (Int(b[113]) << 16) | (Int(b[114]) << 24)
                dec.append("count=\(b[115]) scan=\(scan)")
            }
            out += "\(ms)ms \(probeHex(b, limit: 116)) | \(dec.joined(separator: " "))\n"
        }
    }
    let dir = touchLogDir
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try? out.write(toFile: dir + "/mt_probe_raw.log", atomically: true, encoding: .utf8)
    logLine("RAW probe finished -> logs/mt_probe_raw.log")
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { NSApp.terminate(nil) }
}

func startSteps() {
    activeStepDefs = rawMode ? rawStepDefs : stepDefs
    stepDataList = activeStepDefs.map { _ in StepData() }
    rawDataList = activeStepDefs.map { _ in RawStepData() }
    let scr = NSScreen.screens.first(where: { $0.frame.origin.x < 0 }) ?? NSScreen.main ?? NSScreen.screens.first
    if let s = scr {
        let f = s.frame
        let w: CGFloat = 820, h: CGFloat = 140
        let rect = NSRect(x: f.midX - w / 2, y: f.midY - h / 2, width: w, height: h)
        let p = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.backgroundColor = NSColor.black.withAlphaComponent(0.8)
        p.level = .screenSaver
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .stationary]
        let tf = NSTextField(frame: NSRect(x: 10, y: 10, width: w - 20, height: h - 20))
        tf.stringValue = "準備中…"
        tf.font = NSFont.systemFont(ofSize: 42, weight: .bold)
        tf.textColor = .white
        tf.alignment = .center
        tf.isBezeled = false
        tf.drawsBackground = false
        tf.isEditable = false
        tf.lineBreakMode = .byTruncatingTail
        p.contentView?.addSubview(tf)
        stepLabel = tf
        p.orderFrontRegardless()
        stepPanel = p
    }
    stepIndex = 0
    stepPhase = "prep"
    stepPhaseEnd = Date().addingTimeInterval(5)
    logLine("STEPS probe armed: \(activeStepDefs.count) steps x (5s prep + 10s run)")
    stepsTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in stepsTick() }
}

func stepsTick() {
    guard stepIndex >= 0, stepIndex < activeStepDefs.count else { return }
    let now = Date()
    let remain = max(0, Int(stepPhaseEnd.timeIntervalSince(now).rounded(.up)))
    if stepPhase == "prep" {
        stepLabel?.stringValue = wrapLabel20("次: \(activeStepDefs[stepIndex].1)（\(remain)）")
        if now >= stepPhaseEnd {
            stepPhase = "run"
            stepStartTime = now
            stepPhaseEnd = now.addingTimeInterval(10)
            logLine("STEP \(activeStepDefs[stepIndex].0) start")
        }
    } else if stepPhase == "run" {
        stepLabel?.stringValue = wrapLabel20("\(activeStepDefs[stepIndex].1)（残り \(remain) 秒）")
        if now >= stepPhaseEnd {
            let d = stepDataList[stepIndex]
            logLine("STEP \(activeStepDefs[stepIndex].0) end counts=\(d.counts)")
            stepIndex += 1
            if stepIndex >= activeStepDefs.count {
                finishSteps()
            } else {
                stepPhase = "prep"
                stepPhaseEnd = now.addingTimeInterval(5)
            }
        }
    }
}

func finishSteps() {
    stepPhase = "done"
    stepsTimer?.invalidate()
    stepPanel?.orderOut(nil)
    if rawMode { finishRaw(); return }
    var out = "MT PROBE STEPS \(Date())\n"
    for (i, def) in stepDefs.enumerated() {
        let d = stepDataList[i]
        var pressCounts: [String: Int] = [:]
        var prevKeys = Set<Int>()
        for (_, b) in d.raw9 {
            var keys = Set<Int>()
            if b.count > 3 { for k in b[3...] where k != 0 { keys.insert(Int(k)) } }
            let mod = b.count >= 2 ? Int(b[1]) : 0
            for k in keys.subtracting(prevKeys) {
                pressCounts["mod=0x\(String(mod, radix: 16)) key=0x\(String(k, radix: 16))", default: 0] += 1
            }
            prevKeys = keys
        }
        let pc = pressCounts.isEmpty ? "-" : pressCounts.map { "\($0.key)×\($0.value)" }.sorted().joined(separator: ", ")
        let line = "STEP \(def.0): id7=\(d.counts[7] ?? 0) id9=\(d.counts[9] ?? 0) id1=\(d.counts[1] ?? 0) btnTrans=\(d.btnTransitions) maxJump=\(Int(d.maxJump)) id9press: \(pc)"
        logLine("PROBE SUMMARY \(line)")
        out += "\n== \(def.0) ==\n\(line)\n"
        if d.minX != Int.max { out += "id7 range x \(d.minX)...\(d.maxX) y \(d.minY)...\(d.maxY)\n" }
        out += "-- id9 raw (\(d.raw9.count)) --\n"
        for (ms, b) in d.raw9 { out += "\(ms)ms \(probeHex(b))\n" }
        out += "-- id7 raw first 20 (stored \(d.raw7.count)) --\n"
        for (ms, b) in d.raw7.prefix(20) { out += "\(ms)ms \(probeHex(b))\n" }
    }
    let dir = touchLogDir
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try? out.write(toFile: dir + "/mt_probe_steps.log", atomically: true, encoding: .utf8)
    logLine("STEPS probe finished -> logs/mt_probe_steps.log")
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { NSApp.terminate(nil) }
}


func probeHex(_ b: [UInt8], limit: Int = 90) -> String {
    b.prefix(limit).map { String(format: "%02x", $0) }.joined(separator: " ")
}

func probeRecord(id: UInt32, report: UnsafeMutablePointer<UInt8>, reportLength: CFIndex) {
    let id = Int(id)
    let bytes = [UInt8](UnsafeBufferPointer(start: report, count: reportLength))
    probeCounts[id, default: 0] += 1
    if probeFirstTouch == nil {
        probeFirstTouch = Date()
        logLine("PROBE first touch report (id \(id))")
    }
    if probeLast[id] != bytes {
        probeLast[id] = bytes
        if (probeSamples[id]?.count ?? 0) < 8 {
            probeSamples[id, default: []].append(probeHex(bytes))
        }
    }
}

func probeFinish() {
    probeTimer?.invalidate()
    probeTimer = nil
    logLine("PROBE === capture summary ===")
    if probeCounts.isEmpty { logLine("PROBE (no reports at all)") }
    for id in probeCounts.keys.sorted() {
        logLine("PROBE report id \(id): \(probeCounts[id]!) reports")
        for s in probeSamples[id] ?? [] { logLine("PROBE sample: \(s)") }
    }
    if let dev = gDevice {
        for (fid, size) in [(10, 8), (68, 257)] {
            logLine("PROBE reading feature id=\(fid)")
            var b = [UInt8](repeating: 0, count: size)
            var len = size
            let r = b.withUnsafeMutableBufferPointer { ptr -> IOReturn in
                IOHIDDeviceGetReport(dev, kIOHIDReportTypeFeature, CFIndex(fid), ptr.baseAddress!, &len)
            }
            logLine("PROBE feature id=\(fid) result=0x\(String(r, radix: 16)) len=\(len) data: \(probeHex(Array(b.prefix(len)), limit: 300))")
        }
    } else {
        logLine("PROBE no device for feature reads")
    }
    logLine("PROBE === end ===")
    NSApp.terminate(nil)
}

func runMTProbe() {
    // The engine runs as usual (status item + seize + Bridge); the probe
    // only adds its extra report callback (see deviceCallback) and this
    // watcher, which finishes the capture and quits the app.
    logLine("PROBE watcher armed (engine path)")
    probeStart = Date()
    probeTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
        if let ft = probeFirstTouch {
            if Date().timeIntervalSince(ft) > 20 { probeFinish() }
        } else if Date().timeIntervalSince(probeStart) > 240 {
            logLine("PROBE no touch within wait limit")
            probeFinish()
        }
    }
}

// ---- App delegate / menu bar UI ----
// Stage C2 §4: refuse to start when another instance of the same bundle is
// already running. Two instances fight over the exclusive (seize) open and
// the later one silently receives no input (stage C report §2).
// --allow-multiple overrides.
