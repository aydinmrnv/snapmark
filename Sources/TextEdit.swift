import Cocoa
import CoreText
import Vision
import UniformTypeIdentifiers

// Edit Text: click text that is part of a screenshot, retype it, and Snapmark redraws it in a matching
// font, size and color over a rebuilt background. Detection uses Vision; matching renders the same words
// in candidate fonts and keeps the one whose letter shapes overlap the original best.

// MARK: - Font description

/// A font that can be rebuilt at any size (system fonts can't be reliably recreated from their names).
struct FontSpec: Equatable {
    enum Family: Equatable {
        case system, mono, serif, rounded, named(String)
    }
    var family: Family
    var weight: CGFloat          // NSFont.Weight raw value
    var size: CGFloat?           // points; nil = follow the annotation's size slider

    static let weights: [(String, CGFloat)] = [
        ("Light", NSFont.Weight.light.rawValue), ("Regular", NSFont.Weight.regular.rawValue),
        ("Medium", NSFont.Weight.medium.rawValue), ("Semibold", NSFont.Weight.semibold.rawValue),
        ("Bold", NSFont.Weight.bold.rawValue), ("Heavy", NSFont.Weight.heavy.rawValue),
    ]

    func font(_ size: CGFloat) -> NSFont {
        let w = NSFont.Weight(weight)
        switch family {
        case .system: return .systemFont(ofSize: size, weight: w)
        case .mono: return .monospacedSystemFont(ofSize: size, weight: w)
        case .serif, .rounded:
            let base = NSFont.systemFont(ofSize: size, weight: w)
            let design: NSFontDescriptor.SystemDesign = family == .serif ? .serif : .rounded
            guard let d = base.fontDescriptor.withDesign(design) else { return base }
            return NSFont(descriptor: d, size: size) ?? base
        case .named(let name):
            let d = NSFontDescriptor(fontAttributes: [.family: name, .traits: [NSFontDescriptor.TraitKey.weight: weight]])
            let m = d.matchingFontDescriptor(withMandatoryKeys: [.family]) ?? d
            return NSFont(descriptor: m, size: size) ?? .systemFont(ofSize: size, weight: w)
        }
    }

    var familyName: String {
        switch family {
        case .system: return "System (SF Pro)"
        case .mono: return "System Mono (SF Mono)"
        case .serif: return "System Serif (New York)"
        case .rounded: return "System Rounded"
        case .named(let n): return n
        }
    }

    var weightName: String {
        FontSpec.weights.min { abs($0.1 - weight) < abs($1.1 - weight) }?.0 ?? "Regular"
    }

    /// Families offered first in the font menu (the rest of the installed families follow).
    static let common: [Family] = [.system, .mono, .serif, .rounded, .named("Helvetica Neue"), .named("Arial"),
                                   .named("Avenir Next"), .named("Georgia"), .named("Times New Roman"),
                                   .named("Verdana"), .named("Menlo"), .named("Courier New")]

    /// Fonts tried when matching text in a screenshot.
    static var candidates: [FontSpec] {
        let installed = Set(NSFontManager.shared.availableFontFamilies)
        var out: [FontSpec] = []
        for w in [NSFont.Weight.light, .regular, .medium, .semibold, .bold, .heavy] { out.append(FontSpec(family: .system, weight: w.rawValue)) }
        for w in [NSFont.Weight.regular, .medium, .bold] { out.append(FontSpec(family: .mono, weight: w.rawValue)) }
        for w in [NSFont.Weight.regular, .bold] {
            out.append(FontSpec(family: .serif, weight: w.rawValue))
            out.append(FontSpec(family: .rounded, weight: w.rawValue))
        }
        for name in ["Helvetica Neue", "Arial", "Avenir Next", "Georgia", "Times New Roman", "Verdana", "Menlo", "Courier New"] where installed.contains(name) {
            for w in [NSFont.Weight.regular, .bold] { out.append(FontSpec(family: .named(name), weight: w.rawValue)) }
        }
        return out
    }
}

// MARK: - Detection

/// One line of text found in the image (points, top-left origin).
struct TextLine {
    var rect: CGRect
    var text: String
}

enum TextDetect {
    static func lines(in image: CGImage, scale: CGFloat, completion: @escaping ([TextLine]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let out = linesSync(in: image, scale: scale)
            DispatchQueue.main.async { completion(out) }
        }
    }

    static func linesSync(in image: CGImage, scale: CGFloat) -> [TextLine] {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = false      // keep code, numbers and names exactly as shown
        try? VNImageRequestHandler(cgImage: image, options: [:]).perform([req])
        let W = CGFloat(image.width), H = CGFloat(image.height)
        return (req.results ?? []).compactMap { o in
            guard let s = o.topCandidates(1).first?.string, !s.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            let b = o.boundingBox
            let r = CGRect(x: b.minX * W / scale, y: (1 - b.maxY) * H / scale, width: b.width * W / scale, height: b.height * H / scale)
            return TextLine(rect: r, text: s)
        }
    }
}

// MARK: - Matching

struct TextMatch {
    var text: String
    var spec: FontSpec           // includes the matched size
    var origin: CGPoint          // where NSString.draw(at:) puts it (points, top-left of the line box)
    var color: NSColor
    var background: NSColor
    var patchRect: CGRect        // points
    var patch: NSImage           // rebuilt background that hides the original text
    var score: CGFloat           // 0…1 overlap of the matched glyphs with the original
}

enum TextMatcher {
    /// RGBA pixels of a region, row 0 = top.
    struct Pixels {
        let w: Int, h: Int
        var d: [UInt8]
        func px(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            let i = (y * w + x) * 4
            return (Int(d[i]), Int(d[i + 1]), Int(d[i + 2]))
        }
    }

    static func pixels(_ img: CGImage, _ r: CGRect) -> Pixels? {
        guard let crop = img.cropping(to: r) else { return nil }
        let w = crop.width, h = crop.height
        var d = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &d, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
        return Pixels(w: w, h: h, d: d)
    }

    static func median(_ v: [Int]) -> Int { v.isEmpty ? 0 : v.sorted()[v.count / 2] }

    static func match(base: CGImage, scale: CGFloat, line: TextLine) -> TextMatch? {
        let lh = line.rect.height * scale
        // The region we study: the line box plus some room above/below for ascenders, accents and the background.
        let bounds = CGRect(x: 0, y: 0, width: base.width, height: base.height)
        let R = CGRect(x: line.rect.minX * scale - lh * 0.4 - 3, y: line.rect.minY * scale - lh * 0.35 - 3,
                       width: line.rect.width * scale + lh * 0.8 + 6, height: lh * 1.7 + 6).integral.intersection(bounds)
        guard R.width > 8, R.height > 8, let P = pixels(base, R) else { return nil }
        let W = P.w, H = P.h

        // Background: median of the region's outer ring.
        var ring: [(Int, Int, Int)] = []
        for x in 0..<W { ring.append(P.px(x, 0)); ring.append(P.px(x, H - 1)) }
        for y in 0..<H { ring.append(P.px(0, y)); ring.append(P.px(W - 1, y)) }
        let bg = (median(ring.map { $0.0 }), median(ring.map { $0.1 }), median(ring.map { $0.2 }))
        func dist(_ c: (Int, Int, Int)) -> Int { max(abs(c.0 - bg.0), abs(c.1 - bg.1), abs(c.2 - bg.2)) }

        // Ink = pixels clearly different from the background, inside the core line band.
        var dists = [Int](repeating: 0, count: W * H)
        for y in 0..<H { for x in 0..<W { dists[y * W + x] = dist(P.px(x, y)) } }
        let core = CGRect(x: line.rect.minX * scale - R.minX - lh * 0.3, y: line.rect.minY * scale - R.minY - lh * 0.22,
                          width: line.rect.width * scale + lh * 0.6, height: lh * 1.44)
        let cx0 = max(0, Int(core.minX)), cx1 = min(W, Int(core.maxX.rounded(.up)))
        let cy0 = max(0, Int(core.minY)), cy1 = min(H, Int(core.maxY.rounded(.up)))
        guard cx1 > cx0, cy1 > cy0 else { return nil }
        var coreD: [Int] = []
        for y in cy0..<cy1 { for x in cx0..<cx1 { coreD.append(dists[y * W + x]) } }
        coreD.sort()
        let maxD = coreD[min(coreD.count - 1, Int(Double(coreD.count) * 0.985))]
        guard maxD >= 40 else { return nil }
        let thr = max(28, maxD * 45 / 100)
        var ink = [Bool](repeating: false, count: W * H)
        var bx0 = W, bx1 = -1, by0 = H, by1 = -1
        var tr = 0, tg = 0, tb = 0, tn = 0
        for y in cy0..<cy1 {
            for x in cx0..<cx1 where dists[y * W + x] > thr {
                ink[y * W + x] = true
                bx0 = min(bx0, x); bx1 = max(bx1, x); by0 = min(by0, y); by1 = max(by1, y)
                if dists[y * W + x] >= maxD * 85 / 100 { let c = P.px(x, y); tr += c.0; tg += c.1; tb += c.2; tn += 1 }
            }
        }
        guard bx1 > bx0, by1 > by0, tn > 0 else { return nil }
        let B = CGRect(x: bx0, y: by0, width: bx1 - bx0 + 1, height: by1 - by0 + 1)   // ink box, R coords (top-left)
        let textColor = NSColor(srgbRed: CGFloat(tr / tn) / 255, green: CGFloat(tg / tn) / 255, blue: CGFloat(tb / tn) / 255, alpha: 1)
        let bgColor = NSColor(srgbRed: CGFloat(bg.0) / 255, green: CGFloat(bg.1) / 255, blue: CGFloat(bg.2) / 255, alpha: 1)

        // Try each candidate font: scale it so its ink width equals the original's, line them up, score the overlap.
        // Fonts are laid out at their point size (system fonts change shape and spacing with size) and
        // measured in pixels.
        func measure(_ spec: FontSpec, _ pt: CGFloat) -> (CTLine, CGRect) {
            let l = ctLine(line.text, spec.font(pt))
            let r = CTLineGetImageBounds(l, nil)
            return (l, CGRect(x: r.minX * scale, y: r.minY * scale, width: r.width * scale, height: r.height * scale))
        }
        var best: (FontSpec, CGFloat, CGPoint, CGFloat)?   // spec, size pt, CT origin (R pixel coords, y up), score
        for spec in FontSpec.candidates {
            let (_, ib100) = measure(spec, 100)
            guard ib100.width > 1, ib100.height > 1 else { continue }
            var size = 100 * B.width / ib100.width
            guard ib100.height * size / 100 / B.height > 0.65, ib100.height * size / 100 / B.height < 1.5 else { continue }
            var (l, ib) = measure(spec, size)
            for _ in 0..<2 where ib.width > 1 {
                size *= B.width / ib.width
                (l, ib) = measure(spec, size)
            }
            let hr = ib.height / B.height
            guard hr > 0.75, hr < 1.3 else { continue }
            // Line up the ink boxes, then allow a pixel of jitter either way (anti-aliasing shifts the edges).
            let o0 = CGPoint(x: B.minX - ib.minX, y: CGFloat(H) - B.minY - ib.maxY)
            for dy in [-1.0, 0, 1] {
                for dx in [-1.0, 0, 1] {
                    let o = CGPoint(x: o0.x + dx, y: o0.y + dy)
                    let score = overlap(l, origin: o, scale: scale, ink: ink, W: W, H: H, box: B)
                    if best == nil || score > best!.3 { best = (spec, size, o, score) }
                }
            }
        }
        guard let (spec0, sizePt, ctOrigin, score) = best else { return nil }

        // Patch: rebuild the background under the ink box from the pixels around it.
        let pad = max(2, Int((lh * 0.12).rounded()))
        let px0 = max(1, bx0 - pad), px1 = min(W - 2, bx1 + pad), py0 = max(1, by0 - pad), py1 = min(H - 2, by1 + pad)
        guard px1 > px0, py1 > py0, let patch = coonsPatch(P, x0: px0, x1: px1, y0: py0, y1: py1, scale: scale) else { return nil }
        let patchRect = CGRect(x: (R.minX + CGFloat(px0)) / scale, y: (R.minY + CGFloat(py0)) / scale,
                               width: CGFloat(px1 - px0 + 1) / scale, height: CGFloat(py1 - py0 + 1) / scale)

        var spec = spec0
        // UI text is almost always set in whole points; snap when the fit is that close.
        spec.size = abs(sizePt - sizePt.rounded()) < 0.2 ? sizePt.rounded() : (sizePt * 10).rounded() / 10
        let font = spec.font(spec.size!)
        let baselineY = (R.minY + CGFloat(H) - ctOrigin.y) / scale
        let origin = CGPoint(x: (R.minX + ctOrigin.x) / scale, y: baselineY - font.ascender)
        return TextMatch(text: line.text, spec: spec, origin: origin, color: textColor, background: bgColor,
                         patchRect: patchRect, patch: patch, score: score)
    }

    static func ctLine(_ s: String, _ f: NSFont) -> CTLine {
        CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: [.font: f]))
    }

    /// Intersection-over-union of the rendered line's ink with the original ink, inside the ink box.
    static func overlap(_ l: CTLine, origin: CGPoint, scale: CGFloat, ink: [Bool], W: Int, H: Int, box: CGRect) -> CGFloat {
        var g = [UInt8](repeating: 0, count: W * H)
        guard let ctx = CGContext(data: &g, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return 0 }
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        ctx.translateBy(x: origin.x, y: origin.y)
        ctx.scaleBy(x: scale, y: scale)
        ctx.textPosition = .zero
        CTLineDraw(l, ctx)   // black glyphs on white
        let b = box.insetBy(dx: -3, dy: -3).intersection(CGRect(x: 0, y: 0, width: W, height: H))
        var inter = 0, uni = 0
        for y in Int(b.minY)..<Int(b.maxY) {
            for x in Int(b.minX)..<Int(b.maxX) {
                let a = ink[y * W + x], r = g[y * W + x] < 145   // row 0 of the bitmap is the top
                if a && r { inter += 1 }
                if a || r { uni += 1 }
            }
        }
        return uni == 0 ? 0 : CGFloat(inter) / CGFloat(uni)
    }

    /// Fill a rectangle by blending its four surrounding edges (a Coons patch): flat backgrounds stay flat,
    /// gradients carry through. Edge samples are median-filtered so stray glyph pixels don't streak.
    static func coonsPatch(_ P: Pixels, x0: Int, x1: Int, y0: Int, y1: Int, scale: CGFloat) -> NSImage? {
        let w = x1 - x0 + 1, h = y1 - y0 + 1
        func smooth(_ v: [(Int, Int, Int)]) -> [(Double, Double, Double)] {
            let k = 4
            return v.indices.map { i in
                let s = v[max(0, i - k)...min(v.count - 1, i + k)]
                return (Double(median(s.map { $0.0 })), Double(median(s.map { $0.1 })), Double(median(s.map { $0.2 })))
            }
        }
        let top = smooth((0..<w).map { P.px(x0 + $0, y0 - 1) })
        let bot = smooth((0..<w).map { P.px(x0 + $0, y1 + 1) })
        let lef = smooth((0..<h).map { P.px(x0 - 1, y0 + $0) })
        let rig = smooth((0..<h).map { P.px(x1 + 1, y0 + $0) })
        let c00 = top[0], c10 = top[w - 1], c01 = bot[0], c11 = bot[w - 1]
        var out = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h {
            let v = h == 1 ? 0 : Double(y) / Double(h - 1)
            for x in 0..<w {
                let u = w == 1 ? 0 : Double(x) / Double(w - 1)
                func ch(_ k: KeyPath<(Double, Double, Double), Double>) -> UInt8 {
                    let val = (1 - v) * top[x][keyPath: k] + v * bot[x][keyPath: k] + (1 - u) * lef[y][keyPath: k] + u * rig[y][keyPath: k]
                        - ((1 - u) * (1 - v) * c00[keyPath: k] + u * (1 - v) * c10[keyPath: k] + (1 - u) * v * c01[keyPath: k] + u * v * c11[keyPath: k])
                    return UInt8(max(0, min(255, val.rounded())))
                }
                let i = (y * w + x) * 4
                out[i] = ch(\.0); out[i + 1] = ch(\.1); out[i + 2] = ch(\.2)
            }
        }
        guard let ctx = CGContext(data: &out, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let cg = ctx.makeImage() else { return nil }
        return NSImage(cgImage: cg, size: CGSize(width: CGFloat(w) / scale, height: CGFloat(h) / scale))
    }
}

// MARK: - Self-test (`--test-edittext outdir`)

/// Renders sample UI text in known fonts, finds and matches it, and reports how close the redraw is.
enum TextEditTest {
    static func run(outDir: URL) {
        let scale: CGFloat = 2
        let size = CGSize(width: 760, height: 470)
        let samples: [(String, NSFont, NSColor, NSColor?)] = [
            ("Account Settings", .systemFont(ofSize: 22, weight: .bold), .labelColor, nil),
            ("Email notifications are turned off", .systemFont(ofSize: 13), NSColor(white: 0.25, alpha: 1), nil),
            ("Save Changes", .systemFont(ofSize: 14, weight: .semibold), .white, NSColor(srgbRed: 0.12, green: 0.45, blue: 0.95, alpha: 1)),
            ("let total = price * 1.2", .monospacedSystemFont(ofSize: 13, weight: .regular), NSColor(srgbRed: 0.85, green: 0.9, blue: 1, alpha: 1), NSColor(white: 0.12, alpha: 1)),
            ("Invoice #4471 is overdue", NSFont(name: "Georgia", size: 16) ?? .systemFont(ofSize: 16), NSColor(srgbRed: 0.7, green: 0.1, blue: 0.1, alpha: 1), nil),
            ("Last updated 3 minutes ago", NSFont(name: "Helvetica Neue", size: 12) ?? .systemFont(ofSize: 12), .secondaryLabelColor, nil),
        ]
        let rows: [CGFloat] = [30, 95, 150, 225, 300, 380]
        guard let base = Renderer.bitmap(size: size, scale: scale, {
            NSGraphicsContext.current?.cgContext.setShouldSmoothFonts(false)
            let g = NSGradient(starting: NSColor(white: 0.99, alpha: 1), ending: NSColor(white: 0.93, alpha: 1))
            g?.draw(in: CGRect(origin: .zero, size: size), angle: 90)
            for ((s, f, c, bg), y) in zip(samples, rows) {
                let ts = (s as NSString).size(withAttributes: [.font: f])
                if let bg { bg.setFill(); NSBezierPath(roundedRect: CGRect(x: 30, y: y - 10, width: ts.width + 40, height: ts.height + 20), xRadius: 8, yRadius: 8).fill() }
                NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
                    (s as NSString).draw(at: CGPoint(x: bg == nil ? 40 : 50, y: y), withAttributes: [.font: f, .foregroundColor: c])
                }
            }
        }) else { print("render failed"); return }
        let doc = ImageDoc(base: base, scale: scale)
        let lines = TextDetect.linesSync(in: base, scale: scale)
        print("found \(lines.count) lines")
        var report: [String] = []
        let edited = ImageDoc(base: base, scale: scale)
        for l in lines {
            guard let m = TextMatcher.match(base: base, scale: scale, line: l) else { report.append("✗ \(l.text): no match"); continue }
            var a = Annotation(tool: .edittext, a: m.origin, b: m.origin, color: m.color, width: 5)
            a.text = m.text; a.fontSpec = m.spec; a.patch = m.patch; a.patchRect = m.patchRect; a.bgColor = m.background
            doc.items.append(a)
            var e = a; e.text = ["Account Settings": "Billing & Plans", "Save Changes": "Update Card", "Invoice #4471 is overdue": "Invoice #4471 was paid"][m.text] ?? m.text + " (edited)"
            edited.items.append(e)
            report.append(String(format: "%@  →  %@ %@ %.1fpt  IoU %.2f", l.text, m.spec.familyName, m.spec.weightName, m.spec.size ?? 0, m.score))
        }
        report.forEach { print($0) }
        guard let rt = Renderer.flatten(doc), let ed = Renderer.flatten(edited) else { return }
        // Mean absolute difference between the original and the redrawn image, inside the text lines.
        var total = 0.0, n = 0.0
        for l in lines {
            let r = CGRect(x: l.rect.minX * scale, y: l.rect.minY * scale, width: l.rect.width * scale, height: l.rect.height * scale).integral
            guard let p1 = TextMatcher.pixels(base, r), let p2 = TextMatcher.pixels(rt, r) else { continue }
            var d = 0.0
            for i in stride(from: 0, to: p1.d.count, by: 4) {
                d += Double(abs(Int(p1.d[i]) - Int(p2.d[i])) + abs(Int(p1.d[i + 1]) - Int(p2.d[i + 1])) + abs(Int(p1.d[i + 2]) - Int(p2.d[i + 2]))) / 3
            }
            let mean = d / Double(p1.d.count / 4)
            total += mean; n += 1
            print(String(format: "  round-trip diff %-36@ %.1f / 255", l.text, mean))
        }
        print(String(format: "average round-trip diff %.1f / 255", total / max(n, 1)))
        for (img, name) in [(base, "before.png"), (rt, "roundtrip.png"), (ed, "edited.png")] {
            _ = Renderer.write(img, to: outDir.appendingPathComponent(name), type: .png, scale: scale)
        }
    }
}
