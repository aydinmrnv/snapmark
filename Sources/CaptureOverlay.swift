import Cocoa
import ScreenCaptureKit
import ApplicationServices

// Snagit-style capture: freeze the screen, highlight windows / UI elements under the
// mouse, click to take one or drag a region, then adjust with handles before capturing.

struct WinInfo { let frame: CGRect; let pid: pid_t; let owner: String; let title: String }
struct CursorSnap { let image: NSImage; let hotSpot: NSPoint; let location: CGPoint }

enum CaptureKind { case smart, window, fullscreen }

/// Global coordinates used throughout: CoreGraphics space (origin top-left of primary display, y down).
enum Geo {
    static var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }
    static func cgRect(_ s: NSScreen) -> CGRect {
        let f = s.frame
        return CGRect(x: f.minX, y: primaryHeight - f.maxY, width: f.width, height: f.height)
    }
    static func mouse() -> CGPoint {
        let m = NSEvent.mouseLocation
        return CGPoint(x: m.x, y: primaryHeight - m.y)
    }
    static func displayID(_ s: NSScreen) -> CGDirectDisplayID {
        (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
    static func screen(at p: CGPoint) -> NSScreen? {
        NSScreen.screens.first { cgRect($0).contains(p) } ?? NSScreen.main
    }
}

/// Capture-screen colors, matched to Snagit's: amber crosshair/outline, blue action buttons, charcoal bars.
let accent = NSColor(srgbRed: 0.98, green: 0.64, blue: 0.06, alpha: 1)
let barBlue = NSColor(srgbRed: 0.12, green: 0.51, blue: 0.85, alpha: 1)
let barGray = NSColor(srgbRed: 0.24, green: 0.25, blue: 0.28, alpha: 1)
let barBackground = NSColor(srgbRed: 0.13, green: 0.14, blue: 0.16, alpha: 0.97)

final class CaptureSession {
    static var current: CaptureSession?

    let kind: CaptureKind
    var windows: [WinInfo] = []
    var shots: [CGDirectDisplayID: CGImage] = [:]
    var overlays: [OverlayWindow] = []
    var views: [OverlayView] = []
    var cursor: CursorSnap?
    var previousApp: NSRunningApplication?
    let axEnabled = AXIsProcessTrusted()

    enum Phase { case hover, pressed(CGPoint), dragging(CGPoint), adjusting }
    var phase: Phase = .hover
    var mouse: CGPoint = .zero
    var hoverStack: [CGRect] = []
    var hoverLevel = 0
    var hoverLabel = ""
    var selection: CGRect = .zero
    var selectionScreen: NSScreen?
    private var activeHandle: Int?
    private var moveOffset: CGPoint?
    private var scrollAccum: CGFloat = 0
    private var hoverPending = false
    private let axQueue = DispatchQueue(label: "snapmark.ax", qos: .userInteractive)
    private var axBusy = false
    private var axPending: (CGPoint, pid_t, CGRect)?

    var hoverRect: CGRect? { hoverStack.indices.contains(hoverLevel) ? hoverStack[hoverLevel] : nil }

    init(kind: CaptureKind) { self.kind = kind }

    // MARK: Start

    static func start(_ kind: CaptureKind, delay: Double) {
        guard current == nil else { return }
        let s = CaptureSession(kind: kind)
        current = s
        if let front = NSWorkspace.shared.frontmostApplication, front != NSRunningApplication.current {
            s.previousApp = front
        }
        // Grab the cursor *before* anything changes on screen.
        s.snapshotCursor()
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            if delay > 0.5 { s.snapshotCursor() }
            Task { @MainActor in await s.freezeAndShow() }
        }
    }

    private func snapshotCursor() {
        let c = NSCursor.currentSystem ?? NSCursor.arrow
        cursor = CursorSnap(image: c.image, hotSpot: c.hotSpot, location: Geo.mouse())
    }

    @MainActor
    private func freezeAndShow() async {
        let screens = NSScreen.screens
        func target(_ s: NSScreen) -> ScreenGrab.Target {
            ScreenGrab.Target(id: Geo.displayID(s), pixels: CGSize(width: s.frame.width * s.backingScaleFactor, height: s.frame.height * s.backingScaleFactor))
        }
        // The screen under the cursor is grabbed first and shown as soon as it's ready; the others follow.
        let main = Geo.screen(at: cursor?.location ?? Geo.mouse()) ?? screens[0]
        let mainT = target(main)
        let first = Task.detached(priority: .userInitiated) { try await ScreenGrab.grab(mainT) }
        let winList = Task.detached(priority: .userInitiated) { CaptureSession.loadWindows() }

        if kind == .fullscreen {
            guard let img = try? await first.value else { failed(); return }
            shots[mainT.id] = img
            selection = Geo.cgRect(main); selectionScreen = main
            finish(.edit)
            return
        }

        for screen in screens {
            let v = OverlayView(session: self, screen: screen)
            let w = OverlayWindow.reuse(screen: screen)
            w.install(v)
            overlays.append(w); views.append(v)
        }
        guard let img = try? await first.value else { failed(); return }
        guard !ended else { return }
        shots[mainT.id] = img
        windows = await winList.value
        show(on: main)
        NSApp.activate(ignoringOtherApps: true)
        mouse = Geo.mouse()
        if let w = overlays.first(where: { ($0.contentView?.subviews.last as? OverlayView)?.screen == main }) {
            w.makeKeyAndOrderFront(nil)
            if let kv = w.contentView?.subviews.last { w.makeFirstResponder(kv) }
        }
        NSCursor.crosshair.set()
        updateHover()
        overlays.forEach { $0.displayIfNeeded() }
        CATransaction.flush()
        let ms = Perf.end("hotkey → overlay visible", log: !Bench.active)
        if Bench.active { Bench.record("hotkey → overlay visible", ms) }

        for screen in screens where screen != main {
            let t = target(screen)
            Task.detached(priority: .userInitiated) {
                let img = try? await ScreenGrab.grab(t)
                await MainActor.run { [weak self] in
                    guard let self, !self.ended, let img else { return }
                    self.shots[t.id] = img
                    self.show(on: screen)
                    self.redraw()
                }
            }
        }
        if Bench.active { DispatchQueue.main.async { Bench.onOverlay?() } }
    }

    private func show(on screen: NSScreen) {
        guard let i = views.firstIndex(where: { $0.screen == screen }) else { return }
        views[i].shot = shots[Geo.displayID(screen)]
        overlays[i].showShot(views[i].shot)
        overlays[i].orderFrontRegardless()
    }

    private func failed() {
        end()
        PermissionsController.shared.show(.screen)
    }

    static func loadWindows() -> [WinInfo] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let screens = NSScreen.screens.map(Geo.cgRect)
        var out: [WinInfo] = []
        for w in list {
            let layer = w[kCGWindowLayer as String] as? Int ?? 0
            let alpha = w[kCGWindowAlpha as String] as? Double ?? 1
            let owner = w[kCGWindowOwnerName as String] as? String ?? ""
            guard alpha > 0.01, layer < 1000, owner != "Window Server",
                  let bd = w[kCGWindowBounds as String], let r = CGRect(dictionaryRepresentation: bd as! CFDictionary),
                  r.width >= 24, r.height >= 24 else { continue }
            // Skip transparent full-screen helper windows (Dock, wallpaper, etc.) that aren't real windows.
            if layer != 0, screens.contains(where: { abs($0.width - r.width) < 2 && abs($0.height - r.height) < 2 }) { continue }
            out.append(WinInfo(frame: r, pid: w[kCGWindowOwnerPID as String] as? pid_t ?? 0, owner: owner,
                               title: w[kCGWindowName as String] as? String ?? ""))
        }
        return out
    }

    // MARK: Hover detection

    func scheduleHover() {
        guard !hoverPending else { return }
        hoverPending = true
        DispatchQueue.main.async { [weak self] in self?.hoverPending = false; self?.updateHover() }
    }

    func updateHover() {
        guard case .hover = phase else { redraw(); return }
        let p = mouse
        var stack: [CGRect] = []
        var label = ""
        let scr = Geo.screen(at: p).map(Geo.cgRect)
        var hitWindow: WinInfo?
        if let w = windows.first(where: { $0.frame.contains(p) }) {
            label = w.owner
            hitWindow = w
            // Keep the element-level levels we already have if we're still inside the same window.
            if kind == .smart, axEnabled, let cur = hoverStack.first, w.frame.contains(cur), cur.contains(p), hoverStack.count > 1 {
                stack = Array(hoverStack.prefix { !$0.equalTo(w.frame) && w.frame.contains($0) })
            }
            if stack.last.map({ !$0.equalTo(w.frame) }) ?? true { stack.append(w.frame) }
        }
        if kind == .smart, axEnabled, let w = hitWindow { requestAX(p, w) }
        if kind == .smart, let s = scr, stack.last.map({ !$0.equalTo(s) }) ?? true {
            stack.append(s)
            if label.isEmpty { label = "Full Screen" }
        }
        if let s = scr { stack = stack.map { $0.intersection(s) }.filter { !$0.isNull && $0.width > 4 && $0.height > 4 } }
        if stack != hoverStack {
            hoverStack = stack
            hoverLevel = stack.firstIndex(where: { $0.width >= 70 && $0.height >= 32 }) ?? 0
        }
        hoverLabel = label
        redraw()
    }

    /// Element lookup is IPC to the other app, so it runs off the main thread; only the newest request is kept.
    private func requestAX(_ p: CGPoint, _ w: WinInfo) {
        axPending = (p, w.pid, w.frame)
        guard !axBusy else { return }
        runNextAX()
    }

    private func runNextAX() {
        guard let (p, pid, frame) = axPending else { axBusy = false; return }
        axPending = nil
        axBusy = true
        axQueue.async { [weak self] in
            let ax = CaptureSession.axStack(pid: pid, at: p, window: frame)
            DispatchQueue.main.async {
                guard let self else { return }
                self.applyAX(ax, at: p, window: frame)
                self.runNextAX()
            }
        }
    }

    private func applyAX(_ ax: [CGRect], at p: CGPoint, window: CGRect) {
        guard case .hover = phase, window.contains(mouse) else { return }
        var stack = ax.filter { !$0.equalTo(window) }
        stack.append(window)
        let scr = Geo.screen(at: mouse).map(Geo.cgRect)
        if let s = scr, !window.equalTo(s) { stack.append(s) }
        if let s = scr { stack = stack.map { $0.intersection(s) }.filter { !$0.isNull && $0.width > 4 && $0.height > 4 } }
        // Only keep element rects that still contain the mouse.
        stack = stack.filter { $0.insetBy(dx: -1, dy: -1).contains(mouse) }
        if stack != hoverStack {
            hoverStack = stack
            hoverLevel = stack.firstIndex(where: { $0.width >= 70 && $0.height >= 32 }) ?? 0
            redraw()
        }
    }

    /// Accessibility hierarchy under the point, smallest first, clipped to the window.
    static func axStack(pid: pid_t, at p: CGPoint, window: CGRect) -> [CGRect] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(p.x), Float(p.y), &hit) == .success, var cur = hit else { return [] }
        var out: [CGRect] = []
        for _ in 0..<14 {
            var roleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(cur, kAXRoleAttribute as CFString, &roleRef)
            let role = roleRef as? String ?? ""
            if role == kAXApplicationRole as String { break }
            if let f = axFrame(cur) {
                let c = f.intersection(window)
                if !c.isNull, c.width >= 14, c.height >= 14, c.insetBy(dx: -1, dy: -1).contains(p) {
                    if let last = out.last {
                        if c.width * c.height > last.width * last.height + 4 { out.append(c) }
                    } else { out.append(c) }
                }
            }
            if role == kAXWindowRole as String { break }
            var parent: CFTypeRef?
            guard AXUIElementCopyAttributeValue(cur, kAXParentAttribute as CFString, &parent) == .success,
                  let par = parent, CFGetTypeID(par) == AXUIElementGetTypeID() else { break }
            cur = par as! AXUIElement
        }
        return out
    }

    static func axFrame(_ el: AXUIElement) -> CGRect? {
        var pRef: CFTypeRef?, sRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &pRef) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sRef) == .success,
              let pv = pRef, let sv = sRef else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        AXValueGetValue(pv as! AXValue, .cgPoint, &pt)
        AXValueGetValue(sv as! AXValue, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }

    // MARK: Events (global coords)

    func mouseMoved(_ p: CGPoint) {
        mouse = p
        if case .hover = phase { scheduleHover() } else { redraw() }
    }

    /// Where the amber "scroll and capture everything" arrow sits for a hovered area (nil if the area is too small).
    static func scrollArrowCenter(for r: CGRect) -> CGPoint? {
        guard r.width >= 220, r.height >= 220 else { return nil }
        return CGPoint(x: r.midX, y: r.maxY - 30)
    }

    func mouseDown(_ p: CGPoint, clickCount: Int) {
        mouse = p
        if case .hover = phase, kind == .smart, let r = hoverRect, let c = CaptureSession.scrollArrowCenter(for: r), hypot(p.x - c.x, p.y - c.y) <= 17 {
            selectionScreen = Geo.screen(at: p)
            selection = clip(r)
            finish(.scroll)
            return
        }
        if case .adjusting = phase {
            if let h = handle(at: p) { activeHandle = h; return }
            if selection.contains(p) {
                if clickCount >= 2 { finish(.edit); return }
                moveOffset = CGPoint(x: p.x - selection.minX, y: p.y - selection.minY)
                return
            }
            hideToolbar()
        }
        phase = .pressed(p)
        redraw()
    }

    func mouseDragged(_ p: CGPoint) {
        mouse = p
        switch phase {
        case .pressed(let s):
            if kind == .smart, hypot(p.x - s.x, p.y - s.y) > 4 {
                selectionScreen = Geo.screen(at: s)
                phase = .dragging(s)
                selection = clip(rect(s, p))
            }
        case .dragging(let s):
            selection = clip(rect(s, p))
        case .adjusting:
            if let h = activeHandle { resize(handle: h, to: p) }
            else if let o = moveOffset {
                var r = selection
                r.origin = CGPoint(x: p.x - o.x, y: p.y - o.y)
                if let sf = selectionScreen.map(Geo.cgRect) {
                    r.origin.x = min(max(r.minX, sf.minX), sf.maxX - r.width)
                    r.origin.y = min(max(r.minY, sf.minY), sf.maxY - r.height)
                }
                selection = r
                positionToolbar()
            }
        case .hover: break
        }
        redraw()
    }

    func mouseUp(_ p: CGPoint) {
        mouse = p
        switch phase {
        case .pressed:
            if let r = hoverRect {
                selectionScreen = Geo.screen(at: p)
                selection = clip(r)
                if kind == .window { finish(.edit) } else { enterAdjust() }
            } else { phase = .hover }
        case .dragging:
            if selection.width >= 4 && selection.height >= 4 { enterAdjust() } else { phase = .hover; updateHover() }
        case .adjusting:
            activeHandle = nil; moveOffset = nil
            selection = selection.standardized
            positionToolbar()
        case .hover: break
        }
        redraw()
    }

    func scroll(_ e: NSEvent) {
        guard case .hover = phase, hoverStack.count > 1 else { return }
        scrollAccum += e.scrollingDeltaY
        let threshold: CGFloat = e.hasPreciseScrollingDeltas ? 18 : 1
        if scrollAccum >= threshold { hoverLevel = min(hoverLevel + 1, hoverStack.count - 1); scrollAccum = 0 }
        else if scrollAccum <= -threshold { hoverLevel = max(hoverLevel - 1, 0); scrollAccum = 0 }
        redraw()
    }

    func keyDown(_ e: NSEvent) -> Bool {
        let cmd = e.modifierFlags.contains(.command)
        switch e.keyCode {
        case 53: // esc
            if case .adjusting = phase { reselect() } else { cancel() }
        case 36, 76: // return
            if case .adjusting = phase { finish(.edit) }
            else if case .hover = phase, let r = hoverRect { selectionScreen = Geo.screen(at: mouse); selection = clip(r); finish(.edit) }
        case 123, 124, 125, 126:
            guard case .adjusting = phase else { return false }
            let d: CGFloat = e.modifierFlags.contains(.shift) ? 10 : 1
            let v: (CGFloat, CGFloat) = [123: (-d, 0), 124: (d, 0), 125: (0, d), 126: (0, -d)][e.keyCode]!
            if e.modifierFlags.contains(.option) { selection.size.width = max(4, selection.width + v.0); selection.size.height = max(4, selection.height + v.1) }
            else { selection = selection.offsetBy(dx: v.0, dy: v.1) }
            selection = clip(selection)
            positionToolbar(); redraw()
        case 8 where cmd: // ⌘C
            if case .adjusting = phase { finish(.copy) }
        case 17 where !cmd: // T: grab text
            if case .adjusting = phase { finish(.text) } else { return false }
        case 1 where !cmd: // S: scrolling capture
            if case .adjusting = phase { finish(.scroll) } else { return false }
        case 35 where !cmd: // P: pin
            if case .adjusting = phase { finish(.pin) } else { return false }
        default:
            return false
        }
        return true
    }

    // MARK: Geometry helpers

    private func rect(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    private func clip(_ r: CGRect) -> CGRect {
        guard let s = selectionScreen.map(Geo.cgRect) else { return r }
        let c = r.standardized.intersection(s)
        return c.isNull ? .zero : c
    }

    /// 0..7: tl, t, tr, r, br, b, bl, l
    func handlePoints(_ r: CGRect) -> [CGPoint] {
        [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.midX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.maxX, y: r.midY),
         CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.midX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.minX, y: r.midY)]
    }

    private func handle(at p: CGPoint) -> Int? {
        handlePoints(selection).firstIndex { hypot($0.x - p.x, $0.y - p.y) <= 8 }
    }

    private func resize(handle h: Int, to p: CGPoint) {
        var minX = selection.minX, minY = selection.minY, maxX = selection.maxX, maxY = selection.maxY
        if [0, 6, 7].contains(h) { minX = p.x }
        if [2, 3, 4].contains(h) { maxX = p.x }
        if [0, 1, 2].contains(h) { minY = p.y }
        if [4, 5, 6].contains(h) { maxY = p.y }
        // Allow dragging past the opposite edge by swapping which handle is active.
        if minX > maxX { swap(&minX, &maxX); activeHandle = [0: 2, 2: 0, 3: 7, 7: 3, 4: 6, 6: 4][h] ?? h }
        if minY > maxY { swap(&minY, &maxY); activeHandle = [0: 6, 6: 0, 1: 5, 5: 1, 2: 4, 4: 2][activeHandle ?? h] ?? activeHandle }
        selection = clip(CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY))
        positionToolbar()
    }

    // MARK: Adjust toolbar

    private func enterAdjust() {
        phase = .adjusting
        NSCursor.arrow.set()
        views.forEach { $0.toolbar?.isHidden = true }
        if let v = views.first(where: { $0.screen == selectionScreen }) {
            v.showToolbar()
            v.window?.makeKeyAndOrderFront(nil)
            v.window?.makeFirstResponder(v)
        }
        positionToolbar()
        redraw()
    }

    private func hideToolbar() { views.forEach { $0.toolbar?.isHidden = true } }
    private func positionToolbar() { views.first(where: { $0.screen == selectionScreen })?.positionToolbar() }

    func redraw() { views.forEach { $0.updateLayers() } }

    // MARK: Finish

    enum Action { case edit, copy, text, pin, scroll }

    func finish(_ action: Action) {
        guard let screen = selectionScreen ?? Geo.screen(at: selection.origin),
              let shot = shots[Geo.displayID(screen)] else { cancel(); return }
        let sf = Geo.cgRect(screen)
        let scale = CGFloat(shot.width) / sf.width
        let local = selection.offsetBy(dx: -sf.minX, dy: -sf.minY)
        let px = CGRect(x: local.minX * scale, y: local.minY * scale, width: local.width * scale, height: local.height * scale)
            .integral.intersection(CGRect(x: 0, y: 0, width: shot.width, height: shot.height))
        guard px.width >= 2, px.height >= 2, let crop = shot.cropping(to: px) else { cancel(); return }
        // Copy the pixels out so the full-screen grabs can be freed right away (and drawing never touches them).
        let img: CGImage = {
            guard let ctx = CGContext(data: nil, width: crop.width, height: crop.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: crop.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return crop }
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
            return ctx.makeImage() ?? crop
        }()
        let origin = CGPoint(x: px.minX / scale + sf.minX, y: px.minY / scale + sf.minY)
        let captured = CGRect(origin: origin, size: CGSize(width: px.width / scale, height: px.height / scale))

        if action == .scroll {
            end()
            MainActor.assumeIsolated { ScrollCapture.start(rect: captured, screen: screen, scale: scale, first: img) }
            return
        }

        var extras: [Annotation] = []
        if let c = cursor, captured.contains(c.location) {
            let o = CGPoint(x: c.location.x - origin.x - c.hotSpot.x, y: c.location.y - origin.y - c.hotSpot.y)
            var a = Annotation(tool: .cursor, a: o, b: CGPoint(x: o.x + c.image.size.width, y: o.y + c.image.size.height),
                               color: .black, width: 1)
            a.image = c.image
            extras.append(a)
        }

        let prev = previousApp
        end()
        ScreenGrab.playShutter()

        // Grab Text doesn't need a file.
        if action == .text {
            Toast.show("Reading text…", symbol: "text.viewfinder")
            TextGrabber.recognize(img) { text in
                if text.isEmpty { Toast.show("No text found", symbol: "exclamationmark.circle"); return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                let n = text.split(separator: "\n").count
                Toast.show("Copied \(n) line\(n == 1 ? "" : "s") of text")
            }
            prev?.activate()
            return
        }

        // Save to the library in the background; the editor works from the in-memory image right away.
        let url = Bench.active ? FileManager.default.temporaryDirectory.appendingPathComponent("bench.png") : Library.shared.newURL()
        if !Bench.active { Perf.start("capture → editor visible") }
        DispatchQueue.global(qos: .utility).async {
            Renderer.write(img, to: url, type: .png, scale: scale)
            DispatchQueue.main.async { Library.shared.reload() }
        }

        switch action {
        case .edit:
            AppDelegate.shared.openEditor(url, extras: extras, preloaded: ImageDoc(base: img, scale: scale))
        case .copy:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([NSImage(cgImage: img, size: captured.size)])
            Toast.show("Copied to clipboard")
            prev?.activate()
        case .pin:
            let topLeft = NSPoint(x: captured.minX, y: Geo.primaryHeight - captured.minY)
            PinWindow.show(NSImage(cgImage: img, size: captured.size), near: topLeft)
            prev?.activate()
        case .text, .scroll:
            break
        }
    }

    /// Debug: render the capture screen over a given image, with a selection and the toolbar, to a PNG.
    static func snapshot(input: URL, output: URL) {
        guard let src = CGImageSourceCreateWithURL(input as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil),
              let screen = NSScreen.main else { return }
        let s = CaptureSession(kind: .smart)
        let v = OverlayView(session: s, screen: screen)
        let w = OverlayWindow(screen: screen)
        w.install(v)
        s.views = [v]; s.overlays = [w]
        let sf = Geo.cgRect(screen)
        let scaled: CGImage? = {
            let W = Int(sf.width * screen.backingScaleFactor), H = Int(sf.height * screen.backingScaleFactor)
            guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: W, height: H)); return ctx.makeImage()
        }()
        v.shot = scaled; w.showShot(scaled)
        // Hover state with the loupe, then the adjusting state with the toolbar.
        s.mouse = CGPoint(x: sf.minX + sf.width * 0.3, y: sf.minY + sf.height * 0.3)
        s.hoverStack = [CGRect(x: sf.minX + sf.width * 0.2, y: sf.minY + sf.height * 0.2, width: sf.width * 0.3, height: sf.height * 0.25)]
        s.hoverLabel = "Safari"
        v.updateLayers()
        func dump(_ out: URL) {
            guard let root = w.contentView, let layer = root.layer else { return }
            root.layoutSubtreeIfNeeded()
            let W = Int(root.bounds.width * screen.backingScaleFactor), H = Int(root.bounds.height * screen.backingScaleFactor)
            guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return }
            ctx.scaleBy(x: screen.backingScaleFactor, y: screen.backingScaleFactor)
            layer.render(in: ctx)
            if let cg = ctx.makeImage(), let d = CGImageDestinationCreateWithURL(out as CFURL, "public.png" as CFString, 1, nil) {
                CGImageDestinationAddImage(d, cg, nil); CGImageDestinationFinalize(d)
            }
        }
        w.orderBack(nil); w.alphaValue = 0.01
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            dump(output.deletingPathExtension().appendingPathExtension("hover.png"))
            s.selectionScreen = screen
            s.selection = CGRect(x: sf.minX + sf.width * 0.25, y: sf.minY + sf.height * 0.22, width: sf.width * 0.4, height: sf.height * 0.4)
            s.phase = .adjusting
            v.showToolbar()
            v.updateLayers()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { dump(output); exit(0) }
        }
    }

    /// Typed into the toolbar's W × H fields (points shown as pixels).
    func applySize(width: CGFloat, height: CGFloat) {
        guard case .adjusting = phase else { return }
        selection.size = CGSize(width: max(4, width), height: max(4, height))
        if let sf = selectionScreen.map(Geo.cgRect) {
            selection.origin.x = min(selection.minX, sf.maxX - selection.width)
            selection.origin.y = min(selection.minY, sf.maxY - selection.height)
        }
        selection = clip(selection)
        positionToolbar(); redraw()
    }

    func reselect() {
        phase = .hover
        hideToolbar()
        updateHover()
    }

    func cancel() {
        let prev = previousApp
        end()
        if AppDelegate.shared.editorHiddenForCapture { AppDelegate.shared.captureCancelled() } else { prev?.activate() }
    }

    private(set) var ended = false
    private func end() {
        ended = true
        overlays.forEach { $0.alphaValue = 0; $0.ignoresMouseEvents = true }
        let old = overlays
        DispatchQueue.main.async { old.forEach { $0.orderOut(nil); $0.contentView = nil } }
        overlays.removeAll(); views.removeAll()
        ScreenGrab.refreshContent()
        CaptureSession.current = nil
        NSCursor.arrow.set()
    }
}

// MARK: - Overlay window & view (GPU-composited: every mouse move only updates layer paths/positions)

final class OverlayWindow: NSWindow {
    /// Windows are kept between captures: creating a full-screen window costs ~50-100 ms of WindowServer time.
    static var pool: [CGDirectDisplayID: OverlayWindow] = [:]
    static func reuse(screen: NSScreen) -> OverlayWindow {
        let id = Geo.displayID(screen)
        if let w = pool[id], w.frame == screen.frame { return w }
        let w = OverlayWindow(screen: screen)
        pool[id] = w
        return w
    }

    private var container: NSView?

    init(screen: NSScreen) {
        super.init(contentRect: NSRect(origin: .zero, size: screen.frame.size), styleMask: .borderless, backing: .buffered, defer: false)
        setFrame(screen.frame, display: false)
        level = .screenSaver
        isOpaque = true
        hasShadow = false
        acceptsMouseMovedEvents = true
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }

    func install(_ view: OverlayView) {
        alphaValue = 1
        ignoresMouseEvents = false
        // Frozen screenshot as the window's backing layer; overlay layers sit above it.
        let c = NSView(frame: NSRect(origin: .zero, size: frame.size))
        c.wantsLayer = true
        c.layer?.contentsGravity = .resize
        c.layer?.actions = ["contents": NSNull()]
        let host = NSView(frame: c.bounds)
        host.wantsLayer = true
        host.autoresizingMask = [.width, .height]
        c.addSubview(host)
        view.frame = c.bounds
        view.autoresizingMask = [.width, .height]
        c.addSubview(view)
        view.attach(layerHost: host)
        contentView = c
        container = c
    }

    func showShot(_ img: CGImage?) { container?.layer?.contents = img }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class OverlayView: NSView, NSTextFieldDelegate {
    let session: CaptureSession
    let screen: NSScreen
    var shot: CGImage?
    let cgFrame: CGRect
    let scale: CGFloat
    var toolbar: NSView?

    // Everything is a plain CALayer (GPU-composited) or a small shape layer; nothing full-screen is redrawn on the CPU.
    private let dims = (0..<4).map { _ in CALayer() }          // top, bottom, left, right
    private let edges = (0..<4).map { _ in CAShapeLayer() }    // dashed / solid outline, one thin layer per side
    private let handles = (0..<8).map { _ in CALayer() }
    private let hLine = CAShapeLayer()
    private let vLine = CAShapeLayer()
    private let loupe = CALayer()
    private let loupeImage = CALayer()
    private let loupeGrid = CAShapeLayer()
    private let loupeCross = CAShapeLayer()
    private let loupeFooter = CALayer()
    private let scrollArrow = CALayer()
    private let scrollTip = CALayer()
    private var footerKey = "", tipText = ""
    // Magnifier: 15×15 screen pixels at 8 points each, like Snagit's gridded loupe.
    private let cells: CGFloat = 15, cell: CGFloat = 8
    private var loupeSize: CGFloat { cells * cell }
    private let footerH: CGFloat = 40
    private var wField: NSTextField?, hField: NSTextField?

    init(session: CaptureSession, screen: NSScreen) {
        self.session = session
        self.screen = screen
        self.cgFrame = Geo.cgRect(screen)
        self.scale = screen.backingScaleFactor
        super.init(frame: NSRect(origin: .zero, size: screen.frame.size))
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func attach(layerHost host: NSView) {
        guard let root = host.layer else { return }
        let ac = accent.cgColor
        let noAnim: [String: any CAAction] = ["position": NSNull(), "bounds": NSNull(), "path": NSNull(), "contents": NSNull(),
                                             "hidden": NSNull(), "frame": NSNull(), "backgroundColor": NSNull(), "lineDashPattern": NSNull()]
        for d in dims { d.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor }
        for e in edges { e.strokeColor = ac; e.fillColor = nil }
        for h in handles {
            h.backgroundColor = ac
            h.borderColor = NSColor.white.cgColor; h.borderWidth = 1
            h.bounds = CGRect(x: 0, y: 0, width: 8, height: 8)
            h.shadowOpacity = 0.4; h.shadowRadius = 1.5; h.shadowOffset = .zero
        }
        // Full-screen dashed crosshair.
        for (l, horizontal) in [(hLine, true), (vLine, false)] {
            l.strokeColor = ac; l.fillColor = nil; l.lineWidth = 1; l.lineDashPattern = [6, 4]
            let p = CGMutablePath()
            if horizontal { l.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: 1); p.move(to: CGPoint(x: 0, y: 0.5)); p.addLine(to: CGPoint(x: bounds.width, y: 0.5)) }
            else { l.bounds = CGRect(x: 0, y: 0, width: 1, height: bounds.height); p.move(to: CGPoint(x: 0.5, y: 0)); p.addLine(to: CGPoint(x: 0.5, y: bounds.height)) }
            l.path = p
            l.anchorPoint = .zero
        }
        // Magnifier: round pixel grid with an amber cross, sitting on a dark tab that shows the size.
        let L = loupeSize
        loupe.bounds = CGRect(x: 0, y: 0, width: L, height: L)
        loupe.cornerRadius = L / 2; loupe.masksToBounds = true
        loupe.borderColor = NSColor(white: 0.85, alpha: 1).cgColor; loupe.borderWidth = 2
        loupe.backgroundColor = NSColor.black.cgColor
        loupeImage.magnificationFilter = .nearest
        loupe.addSublayer(loupeImage)
        let grid = CGMutablePath()
        for i in 1..<Int(cells) {
            let v = CGFloat(i) * cell
            grid.move(to: CGPoint(x: v, y: 0)); grid.addLine(to: CGPoint(x: v, y: L))
            grid.move(to: CGPoint(x: 0, y: v)); grid.addLine(to: CGPoint(x: L, y: v))
        }
        loupeGrid.frame = loupe.bounds; loupeGrid.path = grid
        loupeGrid.strokeColor = NSColor(white: 0.6, alpha: 0.35).cgColor; loupeGrid.lineWidth = 0.5
        loupe.addSublayer(loupeGrid)
        let c0 = floor(cells / 2) * cell, c1 = c0 + cell, mid = c0 + cell / 2
        let cross = CGMutablePath()
        cross.move(to: CGPoint(x: mid, y: 0)); cross.addLine(to: CGPoint(x: mid, y: c0 - 1))
        cross.move(to: CGPoint(x: mid, y: c1 + 1)); cross.addLine(to: CGPoint(x: mid, y: L))
        cross.move(to: CGPoint(x: 0, y: mid)); cross.addLine(to: CGPoint(x: c0 - 1, y: mid))
        cross.move(to: CGPoint(x: c1 + 1, y: mid)); cross.addLine(to: CGPoint(x: L, y: mid))
        cross.addRect(CGRect(x: c0, y: c0, width: cell, height: cell))
        loupeCross.frame = loupe.bounds; loupeCross.path = cross
        loupeCross.strokeColor = ac; loupeCross.fillColor = nil; loupeCross.lineWidth = 2
        loupe.addSublayer(loupeCross)
        loupeFooter.shadowOpacity = 0.35; loupeFooter.shadowRadius = 4; loupeFooter.shadowOffset = CGSize(width: 0, height: -1)
        scrollArrow.contents = OverlayView.arrowBadge(scale: scale)
        scrollArrow.bounds = CGRect(x: 0, y: 0, width: 34, height: 34)
        scrollArrow.shadowOpacity = 0.4; scrollArrow.shadowRadius = 3; scrollArrow.shadowOffset = CGSize(width: 0, height: -1)
        let all: [CALayer] = dims + edges + handles + [hLine, vLine, scrollArrow, loupeFooter, loupe, scrollTip]
        for l in all {
            l.contentsScale = scale
            l.actions = noAnim
            root.addSublayer(l)
        }
        for l in [loupeImage, loupeGrid, loupeCross] as [CALayer] { l.actions = noAnim; l.contentsScale = scale }
    }

    /// Amber round button with a white down arrow (Snagit's "capture entire scrolling area" marker).
    static func arrowBadge(scale: CGFloat) -> CGImage? {
        let d: CGFloat = 34
        return OverlayView.bitmap(CGSize(width: d, height: d), scale: scale) {
            let r = CGRect(x: 0, y: 0, width: d, height: d)
            accent.setFill(); NSBezierPath(ovalIn: r.insetBy(dx: 1, dy: 1)).fill()
            NSColor.white.withAlphaComponent(0.9).setStroke()
            let ring = NSBezierPath(ovalIn: r.insetBy(dx: 1.5, dy: 1.5)); ring.lineWidth = 1.5; ring.stroke()
            NSColor.white.setFill()
            let a = NSBezierPath()
            a.move(to: CGPoint(x: d / 2 - 3.5, y: 26)); a.line(to: CGPoint(x: d / 2 + 3.5, y: 26))
            a.line(to: CGPoint(x: d / 2 + 3.5, y: 16)); a.line(to: CGPoint(x: d / 2 + 9, y: 16))
            a.line(to: CGPoint(x: d / 2, y: 7)); a.line(to: CGPoint(x: d / 2 - 9, y: 16))
            a.line(to: CGPoint(x: d / 2 - 3.5, y: 16)); a.close(); a.fill()
        }
    }

    /// Draw into a retina bitmap (unflipped, points) and return it as a CGImage.
    static func bitmap(_ size: CGSize, scale: CGFloat, _ body: () -> Void) -> CGImage? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(ceil(size.width * scale)), pixelsHigh: Int(ceil(size.height * scale)),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        body()
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage
    }

    // Convert flipped (top-left) local rects/points into the unflipped layer space.
    private func fy(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: bounds.height - r.maxY, width: r.width, height: r.height) }
    private func local(_ r: CGRect) -> CGRect { r.offsetBy(dx: -cgFrame.minX, dy: -cgFrame.minY) }
    private func local(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x - cgFrame.minX, y: p.y - cgFrame.minY) }
    private func g(_ e: NSEvent) -> CGPoint {
        let p = convert(e.locationInWindow, from: nil)
        return CGPoint(x: p.x + cgFrame.minX, y: p.y + cgFrame.minY)
    }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect, .cursorUpdate, .mouseEnteredAndExited], owner: self))
    }
    override func cursorUpdate(with event: NSEvent) { setCursor() }
    private func setCursor() {
        if case .adjusting = session.phase { NSCursor.arrow.set() } else { NSCursor.crosshair.set() }
    }
    override func mouseEntered(with event: NSEvent) { guard !session.ended else { return }; window?.makeKey(); if !(window?.firstResponder is NSTextView) { window?.makeFirstResponder(self) }; setCursor() }
    override func mouseMoved(with e: NSEvent) { guard !session.ended else { return }; setCursor(); session.mouseMoved(g(e)) }
    override func mouseDown(with e: NSEvent) { guard !session.ended else { return }; window?.makeFirstResponder(self); session.mouseDown(g(e), clickCount: e.clickCount) }
    override func mouseDragged(with e: NSEvent) { guard !session.ended else { return }; session.mouseDragged(g(e)) }
    override func mouseUp(with e: NSEvent) { guard !session.ended else { return }; session.mouseUp(g(e)) }
    override func rightMouseDown(with event: NSEvent) { guard !session.ended else { return }; session.cancel() }
    override func scrollWheel(with e: NSEvent) { guard !session.ended else { return }; session.scroll(e) }
    override func keyDown(with e: NSEvent) { guard !session.ended else { return }; if !session.keyDown(e) { super.keyDown(with: e) } }
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard !session.ended, !(window?.firstResponder is NSTextView) else { return false }
        return session.keyDown(e)
    }

    // MARK: Layer updates

    func updateLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        var focus: CGRect?
        var isSelection = false
        switch session.phase {
        case .hover, .pressed: focus = session.hoverRect
        case .dragging, .adjusting: focus = session.selection; isSelection = true
        }
        let adjusting: Bool = { if case .adjusting = session.phase { return true }; return false }()
        let hovering: Bool = { if case .hover = session.phase { return true }; return false }()
        let onThisScreen = cgFrame.contains(session.mouse)

        // Dim everything except the focus rect, using four solid layers around it.
        let f = focus.map(local).flatMap { $0.intersects(bounds) ? $0.intersection(bounds) : nil }
        if let f {
            dims[0].frame = fy(CGRect(x: 0, y: 0, width: bounds.width, height: f.minY))
            dims[1].frame = fy(CGRect(x: 0, y: f.maxY, width: bounds.width, height: bounds.height - f.maxY))
            dims[2].frame = fy(CGRect(x: 0, y: f.minY, width: f.minX, height: f.height))
            dims[3].frame = fy(CGRect(x: f.maxX, y: f.minY, width: bounds.width - f.maxX, height: f.height))
        } else {
            dims[0].frame = fy(bounds)
            for d in dims.dropFirst() { d.frame = .zero }
        }

        // Outline: amber dashes around the hovered area and the selection.
        if let f {
            let lw: CGFloat = isSelection ? 2 : 3
            let r = f.insetBy(dx: -lw / 2, dy: -lw / 2)
            let sides: [(CGPoint, CGPoint)] = [
                (CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY)), (CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY)),
                (CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.minX, y: r.maxY)), (CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.maxX, y: r.maxY)),
            ]
            for (e, (a, b)) in zip(edges, sides) {
                let box = fy(CGRect(x: min(a.x, b.x) - lw, y: min(a.y, b.y) - lw, width: abs(b.x - a.x) + lw * 2, height: abs(b.y - a.y) + lw * 2))
                e.frame = box
                let p = CGMutablePath()
                let fa = fy(CGRect(origin: a, size: .zero)).origin, fb = fy(CGRect(origin: b, size: .zero)).origin
                p.move(to: CGPoint(x: fa.x - box.minX, y: fa.y - box.minY)); p.addLine(to: CGPoint(x: fb.x - box.minX, y: fb.y - box.minY))
                e.path = p
                e.lineWidth = lw
                e.lineDashPattern = isSelection ? [6, 4] : [8, 5]
                e.isHidden = false
            }
        } else {
            edges.forEach { $0.isHidden = true }
        }

        // Scrolling-capture arrow on the bottom edge of a tall hovered area.
        if hovering, onThisScreen, session.kind == .smart, let r = session.hoverRect, let c = CaptureSession.scrollArrowCenter(for: r) {
            let lc = local(c)
            scrollArrow.position = fy(CGRect(origin: lc, size: .zero)).origin
            scrollArrow.isHidden = false
            let over = hypot(session.mouse.x - c.x, session.mouse.y - c.y) <= 17
            scrollTip.isHidden = !over
            if over {
                if tipText.isEmpty, let (img, sz) = OverlayView.pill("Capture Entire Scrolling Area", font: .systemFont(ofSize: 12, weight: .medium),
                                                                      bg: NSColor(white: 0.12, alpha: 0.92), scale: scale, radius: 4, padX: 8, padY: 4) {
                    scrollTip.contents = img; scrollTip.bounds = CGRect(origin: .zero, size: sz); tipText = "x"
                }
                let s = scrollTip.bounds.size
                scrollTip.frame = fy(CGRect(x: min(max(4, lc.x - s.width / 2), bounds.width - s.width - 4), y: lc.y - 17 - s.height - 6, width: s.width, height: s.height))
            }
        } else {
            scrollArrow.isHidden = true; scrollTip.isHidden = true
        }

        // Square handles on corners and edges.
        if adjusting, let f {
            for (h, p) in zip(handles, session.handlePoints(f)) { h.position = fy(CGRect(origin: p, size: .zero)).origin; h.isHidden = false }
        } else {
            handles.forEach { $0.isHidden = true }
        }

        // Full-screen crosshair + magnifier
        let showCross = onThisScreen && !adjusting
        hLine.isHidden = !showCross; vLine.isHidden = !showCross
        loupe.isHidden = !showCross || shot == nil; loupeFooter.isHidden = loupe.isHidden
        if showCross {
            let m = local(session.mouse)
            hLine.position = fy(CGRect(x: 0, y: m.y.rounded(.down), width: bounds.width, height: 1)).origin
            vLine.position = fy(CGRect(x: m.x.rounded(.down), y: 0, width: 1, height: bounds.height)).origin
            if shot != nil { updateLoupe(at: m, focus: f) }
        }
        if adjusting { syncSizeFields() }
    }

    private func updateLoupe(at m: CGPoint, focus: CGRect?) {
        guard let shot else { return }
        let L = loupeSize
        // Placed down-right of the cursor, flipped to the other side near screen edges.
        var o = CGPoint(x: m.x + 24, y: m.y + 24)
        if o.x + L > bounds.maxX - 6 { o.x = m.x - 24 - L }
        if o.y + L + footerH > bounds.maxY - 6 { o.y = m.y - 24 - L - footerH }
        let box = CGRect(origin: o, size: CGSize(width: L, height: L))
        loupe.frame = fy(box)

        // 15×15 device pixels around the cursor, one 8pt cell each.
        let half = floor(cells / 2)
        let cx = (m.x * scale).rounded(.down), cy = (m.y * scale).rounded(.down)
        let want = CGRect(x: cx - half, y: cy - half, width: cells, height: cells)
        if let crop = shot.cropping(to: want) {
            let got = want.intersection(CGRect(x: 0, y: 0, width: shot.width, height: shot.height))
            let dst = CGRect(x: (got.minX - want.minX) * cell, y: (got.minY - want.minY) * cell,
                             width: CGFloat(crop.width) * cell, height: CGFloat(crop.height) * cell)
            loupeImage.contents = crop
            loupeImage.frame = CGRect(x: dst.minX, y: L - dst.maxY, width: dst.width, height: dst.height)
        }
        // Color of the pixel under the cursor.
        var hex = "", rgb: (CGFloat, CGFloat, CGFloat) = (0, 0, 0)
        if let one = shot.cropping(to: CGRect(x: cx, y: cy, width: 1, height: 1)) {
            var d = [UInt8](repeating: 0, count: 4)
            if let ctx = CGContext(data: &d, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                ctx.draw(one, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                hex = String(format: "#%02X%02X%02X", d[0], d[1], d[2])
                rgb = (CGFloat(d[0]) / 255, CGFloat(d[1]) / 255, CGFloat(d[2]) / 255)
            }
        }
        // Dark tab under the circle: size of what would be captured, then the pixel color.
        let size: String = {
            if case .dragging = session.phase { return "\(Int((session.selection.width * scale).rounded())) x \(Int((session.selection.height * scale).rounded()))" }
            if let f = focus { return "\(Int((f.width * scale).rounded())) x \(Int((f.height * scale).rounded()))" }
            return "\(Int(cx)), \(Int(cy))"
        }()
        let key = size + hex
        if key != footerKey {
            footerKey = key
            let fs = CGSize(width: L, height: L / 2 + footerH)
            loupeFooter.contents = OverlayView.bitmap(fs, scale: scale) {
                NSColor(white: 0.17, alpha: 0.95).setFill()
                NSBezierPath(roundedRect: CGRect(origin: .zero, size: fs), xRadius: 9, yRadius: 9).fill()
                let a1: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white]
                let t1 = size as NSString, s1 = t1.size(withAttributes: a1)
                t1.draw(at: CGPoint(x: (fs.width - s1.width) / 2, y: 20), withAttributes: a1)
                let a2: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium), .foregroundColor: NSColor(white: 0.75, alpha: 1)]
                let t2 = hex as NSString, s2 = t2.size(withAttributes: a2)
                let x2 = (fs.width - s2.width + 14) / 2
                t2.draw(at: CGPoint(x: x2, y: 5), withAttributes: a2)
                NSColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1).setFill()
                let sw = NSBezierPath(roundedRect: CGRect(x: x2 - 14, y: 6.5, width: 10, height: 10), xRadius: 2, yRadius: 2)
                sw.fill(); NSColor(white: 1, alpha: 0.6).setStroke(); sw.lineWidth = 0.75; sw.stroke()
            }
        }
        loupeFooter.frame = fy(CGRect(x: box.minX, y: box.midY, width: L, height: L / 2 + footerH))
    }

    static func pill(_ text: String, font: NSFont, bg: NSColor, scale: CGFloat, radius: CGFloat = 5, padX: CGFloat = 7, padY: CGFloat = 3) -> (CGImage, CGSize)? {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        let ts = (text as NSString).size(withAttributes: attrs)
        let size = CGSize(width: ceil(ts.width + padX * 2), height: ceil(ts.height + padY * 2))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        bg.setFill()
        NSBezierPath(roundedRect: CGRect(origin: .zero, size: size), xRadius: min(radius, size.height / 2), yRadius: min(radius, size.height / 2)).fill()
        (text as NSString).draw(at: CGPoint(x: padX, y: padY), withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()
        guard let cg = rep.cgImage else { return nil }
        return (cg, size)
    }

    // MARK: Toolbar (horizontal, under the selection)

    func showToolbar() {
        if toolbar == nil { toolbar = makeToolbar() }
        toolbar?.isHidden = false
        syncSizeFields(force: true)
        positionToolbar()
    }

    private func makeToolbar() -> NSView {
        // Snagit-style: a compact charcoal strip of square buttons. Blue = capture actions, gray = controls.
        let bg = NSView()
        bg.wantsLayer = true
        bg.layer?.backgroundColor = barBackground.cgColor
        bg.layer?.cornerRadius = 7
        bg.layer?.borderWidth = 0.5
        bg.layer?.borderColor = NSColor.white.withAlphaComponent(0.1).cgColor
        bg.shadow = { let s = NSShadow(); s.shadowBlurRadius = 10; s.shadowColor = NSColor.black.withAlphaComponent(0.5); s.shadowOffset = NSSize(width: 0, height: -2); return s }()
        bg.appearance = NSAppearance(named: .darkAqua)

        func btn(_ sym: String?, _ sel: Selector, _ tip: String, blue: Bool = true, glyph: CaptureBarButton.Glyph? = nil) -> NSView {
            let b = CaptureBarButton(symbol: sym, glyph: glyph, fill: blue ? barBlue : barGray, target: self, action: sel)
            b.toolTip = tip
            return b
        }
        func field() -> NSTextField {
            let f = SizeField()
            f.delegate = self
            f.target = self; f.action = #selector(sizeTyped(_:))
            let nf = NumberFormatter(); nf.allowsFloats = false; nf.minimum = 4; nf.maximum = 20000
            f.formatter = nf
            return f
        }
        let w = field(), h = field()
        wField = w; hField = h
        let times = NSTextField(labelWithString: "×")
        times.font = .systemFont(ofSize: 14, weight: .semibold)
        times.textColor = NSColor(white: 0.85, alpha: 1)

        let image = btn("camera.fill", #selector(doCapture), "Image Capture — open in the editor (Return or double-click)")
        let scrolling = btn(nil, #selector(doScroll), "Scrolling Capture (S)", glyph: .scrolling)
        let copy = btn("doc.on.doc.fill", #selector(doCopy), "Copy to clipboard, skip the editor (⌘C)")
        let text = btn("text.viewfinder", #selector(doText), "Grab Text — copy the text in this area (T)")
        let pin = btn("pin.fill", #selector(doPin), "Pin — float it above all windows (P)")
        let redo = btn("arrow.clockwise", #selector(doReselect), "Redo selection (Esc)", blue: false)
        let cancel = btn("xmark", #selector(doCancel), "Cancel capture", blue: false)

        let stack = NSStackView(views: [image, scrolling, copy, text, pin, w, times, h, redo, cancel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.setCustomSpacing(12, after: pin)
        stack.setCustomSpacing(4, after: w); stack.setCustomSpacing(4, after: times)
        stack.setCustomSpacing(12, after: h)
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        stack.translatesAutoresizingMaskIntoConstraints = false
        bg.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: bg.leadingAnchor), stack.trailingAnchor.constraint(equalTo: bg.trailingAnchor),
            stack.topAnchor.constraint(equalTo: bg.topAnchor), stack.bottomAnchor.constraint(equalTo: bg.bottomAnchor),
        ])
        addSubview(bg)
        bg.setFrameSize(stack.fittingSize)
        return bg
    }

    private var lastSize: CGSize = .zero
    private func syncSizeFields(force: Bool = false) {
        guard let wField, let hField else { return }
        let sz = CGSize(width: (session.selection.width * scale).rounded(), height: (session.selection.height * scale).rounded())
        guard force || sz != lastSize else { return }
        lastSize = sz
        if window?.firstResponder !== wField.currentEditor() { wField.integerValue = Int(sz.width) }
        if window?.firstResponder !== hField.currentEditor() { hField.integerValue = Int(sz.height) }
    }

    @objc private func sizeTyped(_ s: Any?) {
        guard let wField, let hField else { return }
        session.applySize(width: CGFloat(wField.integerValue) / scale, height: CGFloat(hField.integerValue) / scale)
        syncSizeFields(force: true)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.cancelOperation(_:)) { window?.makeFirstResponder(self); syncSizeFields(force: true); return true }
        if sel == #selector(NSResponder.insertNewline(_:)) { sizeTyped(nil); window?.makeFirstResponder(self); return true }
        return false
    }

    func positionToolbar() {
        guard let tb = toolbar, !tb.isHidden else { return }
        let f = local(session.selection)
        let sz = tb.frame.size
        var x = f.midX - sz.width / 2
        x = min(max(8, x), bounds.maxX - sz.width - 8)
        // Below the selection; above it if there's no room; inside the bottom edge as a last resort.
        var y = f.maxY + 12
        if y + sz.height > bounds.maxY - 8 { y = f.minY - sz.height - 12 }
        if y < 8 { y = f.maxY - sz.height - 12 }
        tb.setFrameOrigin(CGPoint(x: x, y: y))
    }

    @objc func doCapture() { session.finish(.edit) }
    @objc func doScroll() { session.finish(.scroll) }
    @objc func doCopy() { session.finish(.copy) }
    @objc func doText() { session.finish(.text) }
    @objc func doPin() { session.finish(.pin) }
    @objc func doCancel() { session.cancel() }
    @objc func doReselect() { session.reselect() }
}

/// Square button in the capture toolbar: a filled tile with a white icon (Snagit's look).
final class CaptureBarButton: NSControl {
    enum Glyph { case scrolling, done }
    private let symbol: NSImage?
    private let glyph: Glyph?
    private let fill: NSColor
    private let title: String?
    private var hovering = false { didSet { needsDisplay = true } }
    private var pressed = false { didSet { needsDisplay = true } }

    init(symbol: String?, glyph: Glyph? = nil, title: String? = nil, fill: NSColor, target: AnyObject, action: Selector, size: NSSize = NSSize(width: 50, height: 42)) {
        self.symbol = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 19, weight: .semibold)) }
        self.glyph = glyph
        self.fill = fill
        self.title = title
        var sz = size
        if let title { sz.width = (title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 14, weight: .semibold)]).width + 48 }
        super.init(frame: NSRect(origin: .zero, size: sz))
        self.target = target; self.action = action
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: sz.width).isActive = true
        heightAnchor.constraint(equalToConstant: sz.height).isActive = true
        setAccessibilityRole(.button)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; NSCursor.arrow.set() }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) { pressed = true }
    override func mouseUp(with event: NSEvent) {
        pressed = false
        if bounds.contains(convert(event.locationInWindow, from: nil)), let action { NSApp.sendAction(action, to: target, from: self) }
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds
        let tile = NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4)
        var c = fill
        if pressed { c = c.blended(withFraction: 0.2, of: .black) ?? c } else if hovering { c = c.blended(withFraction: 0.15, of: .white) ?? c }
        c.setFill(); tile.fill()

        switch glyph {
        case .scrolling:
            // Dashed frame with a camera, plus lighter bands with arrows to the right and below.
            NSGraphicsContext.saveGraphicsState(); tile.addClip()
            NSColor.white.withAlphaComponent(0.16).setFill()
            NSBezierPath(rect: CGRect(x: r.maxX - 14, y: 0, width: 14, height: r.height)).fill()
            NSBezierPath(rect: CGRect(x: 0, y: 0, width: r.maxX - 14, height: 12)).fill()
            NSGraphicsContext.restoreGraphicsState()
            let frame = CGRect(x: 9, y: 15, width: 24, height: 19)
            let dash = NSBezierPath(rect: frame); dash.lineWidth = 1.6; dash.setLineDash([3, 2], count: 2, phase: 0)
            NSColor.white.setStroke(); dash.stroke()
            if let cam = NSImage(systemSymbolName: "camera.fill", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 10, weight: .bold)) {
                drawTinted(cam, in: frame.insetBy(dx: 5, dy: 4))
            }
            arrow(from: CGPoint(x: r.maxX - 11, y: frame.midY), to: CGPoint(x: r.maxX - 3, y: frame.midY))
            arrow(from: CGPoint(x: frame.midX, y: 11), to: CGPoint(x: frame.midX, y: 3))
        case .done:
            NSColor.white.setFill()
            NSBezierPath(roundedRect: CGRect(x: 14, y: r.midY - 6, width: 12, height: 12), xRadius: 2, yRadius: 2).fill()
        case nil:
            if let s = symbol { drawTinted(s, in: CGRect(x: r.midX - 12, y: r.midY - 11, width: 24, height: 22)) }
        }
        if let title {
            let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14, weight: .semibold), .foregroundColor: NSColor.white]
            let ts = (title as NSString).size(withAttributes: a)
            (title as NSString).draw(at: CGPoint(x: 34, y: r.midY - ts.height / 2), withAttributes: a)
        }
    }

    private func drawTinted(_ img: NSImage, in box: CGRect) {
        let k = min(box.width / img.size.width, box.height / img.size.height, 1)
        let s = CGSize(width: img.size.width * k, height: img.size.height * k)
        let tinted = NSImage(size: img.size, flipped: false) { rect in img.draw(in: rect); NSColor.white.set(); rect.fill(using: .sourceAtop); return true }
        tinted.draw(in: CGRect(x: box.midX - s.width / 2, y: box.midY - s.height / 2, width: s.width, height: s.height))
    }

    private func arrow(from a: CGPoint, to b: CGPoint) {
        NSColor.white.set()
        let p = NSBezierPath(); p.lineWidth = 1.8; p.lineCapStyle = .round
        p.move(to: a); p.line(to: b); p.stroke()
        let ang = atan2(b.y - a.y, b.x - a.x), l: CGFloat = 3.6
        let head = NSBezierPath()
        head.move(to: CGPoint(x: b.x + cos(ang) * 1.5, y: b.y + sin(ang) * 1.5))
        head.line(to: CGPoint(x: b.x - cos(ang - 0.7) * l, y: b.y - sin(ang - 0.7) * l))
        head.line(to: CGPoint(x: b.x - cos(ang + 0.7) * l, y: b.y - sin(ang + 0.7) * l))
        head.close(); head.fill()
    }
}

/// Dark, vertically centred number box for the W × H fields.
final class SizeField: NSTextField {
    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 54, height: 26))
        cell = SizeFieldCell(textCell: "")
        isEditable = true; isSelectable = true
        isBordered = false; drawsBackground = true
        backgroundColor = NSColor(srgbRed: 0.08, green: 0.08, blue: 0.09, alpha: 1)
        textColor = .white
        alignment = .center
        font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        focusRingType = .none
        wantsLayer = true
        layer?.cornerRadius = 3
        layer?.borderWidth = 1
        layer?.borderColor = NSColor(white: 0.45, alpha: 1).cgColor
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 54).isActive = true
        heightAnchor.constraint(equalToConstant: 26).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
}

final class SizeFieldCell: NSTextFieldCell {
    private func centered(_ r: NSRect) -> NSRect {
        let h = cellSize(forBounds: r).height
        return NSRect(x: r.minX, y: r.minY + (r.height - h) / 2, width: r.width, height: h)
    }
    override func drawingRect(forBounds r: NSRect) -> NSRect { centered(super.drawingRect(forBounds: r)) }
    override func select(withFrame r: NSRect, in v: NSView, editor t: NSText, delegate d: Any?, start s: Int, length l: Int) {
        super.select(withFrame: centered(r), in: v, editor: t, delegate: d, start: s, length: l)
    }
    override func edit(withFrame r: NSRect, in v: NSView, editor t: NSText, delegate d: Any?, event e: NSEvent?) {
        super.edit(withFrame: centered(r), in: v, editor: t, delegate: d, event: e)
    }
}
