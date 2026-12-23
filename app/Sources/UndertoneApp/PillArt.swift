import SwiftUI

/// Draws every pill style but Classic. `u` runs along the screen edge from
/// the pill's middle and `v` runs inward from the edge, so one set of numbers
/// serves all four edges.
struct PillArt {
    struct RGB: Equatable {
        let red, green, blue: Double

        init(_ hex: UInt32) {
            red = Double((hex >> 16) & 0xFF) / 255
            green = Double((hex >> 8) & 0xFF) / 255
            blue = Double(hex & 0xFF) / 255
        }

        private init(red: Double, green: Double, blue: Double) {
            self.red = red; self.green = green; self.blue = blue
        }

        func mixed(with other: RGB, _ amount: Double) -> RGB {
            RGB(red: red + (other.red - red) * amount, green: green + (other.green - green) * amount,
                blue: blue + (other.blue - blue) * amount)
        }

        func color(_ opacity: Double = 1) -> Color {
            Color(.sRGB, red: red, green: green, blue: blue, opacity: PillPose.unit(opacity))
        }
    }

    /// `core` is the bright line, `glow` the light it throws, and `far` the
    /// second color drifting through it.
    struct Ink {
        let core, glow, far: RGB

        static func ink(_ tint: PillTint, dark: Bool) -> Ink {
            switch (tint, dark) {
            case (.cyan, true): return Ink(core: RGB(0xD8F8FF), glow: RGB(0x33D9FF), far: RGB(0x2F7BFF))
            case (.cyan, false): return Ink(core: RGB(0x00718A), glow: RGB(0x00A6CC), far: RGB(0x2A6BE0))
            case (.plain, true): return Ink(core: RGB(0xFFFFFF), glow: RGB(0xE6ECEF), far: RGB(0x9FB0BA))
            case (.plain, false): return Ink(core: RGB(0x14191C), glow: RGB(0x4A565D), far: RGB(0x7C8A92))
            case (.blue, true): return Ink(core: RGB(0xDCEBFF), glow: RGB(0x5AA9FF), far: RGB(0x7D6BFF))
            case (.blue, false): return Ink(core: RGB(0x0A5FCC), glow: RGB(0x2F86F0), far: RGB(0x6A55E0))
            }
        }
    }

    private static let bodyFill = RGB(0x141416)
    private static let glyph = RGB(0xF5F5F7)
    private static let gray = RGB(0x8E8E93)

    /// The longest stretch of edge the light covers, before the size setting.
    static let maxReach: CGFloat = 400
    /// The window is longer than the light, so the light fades out inside it.
    static let windowLength: CGFloat = 560
    /// The size setting, shrunk where a whole pill would not fit, for the
    /// small pictures in Settings.
    static func fittedScale(_ wanted: CGFloat, style: PillStyle, along: CGFloat) -> CGFloat {
        style == .ripple || style == .trace ? min(wanted, along / 206) : wanted
    }

    /// Room for the deepest drawing, light included, before the size setting.
    static let depth: CGFloat = 96

    let scene: PillArtScene
    let pose: PillPose
    let dark: Bool
    let size: CGSize
    let scale: CGFloat
    private var context: GraphicsContext

    init(context: GraphicsContext, size: CGSize, scene: PillArtScene, pose: PillPose, dark: Bool, scale: CGFloat? = nil) {
        self.context = context
        self.size = size
        self.scene = scene
        self.pose = pose
        self.dark = dark
        self.scale = scale ?? scene.size.scale
        self.context.opacity = (1 - Self.smooth(pose.hover)) * pose.visible
    }

    private var flat: Bool { scene.edge.isHorizontal }
    private var time: Double { pose.time }
    private var ink: Ink { .ink(scene.tint, dark: dark) }
    /// The bright set, for light drawn on the pill's own black.
    private var bright: Ink { .ink(scene.tint, dark: true) }
    private var restGlow: RGB { scene.warm ? ink.glow : Self.gray }
    private var restBright: RGB { scene.warm ? bright.glow : Self.gray }
    private var reach: Double {
        Double(min((flat ? size.width : size.height) / scale, Self.maxReach))
    }
    private var breath: Double { scene.warm ? 0.5 + 0.5 * sin(time * 1.5) : 0.5 }
    /// Green once typed, amber when it was kept raw, red when it failed.
    private var outcome: RGB {
        switch pose.ending {
        case .problem: return RGB(dark ? 0xF2B950 : 0xB26A00)
        case .failed: return RGB(dark ? 0xFF6961 : 0xC62F28)
        default: return RGB(dark ? 0x30D158 : 0x0E8A3A)
        }
    }
    private var outcomeOnBlack: RGB { 
        switch pose.ending {
        case .problem: return RGB(0xF2B950)
        case .failed: return RGB(0xFF6961)
        default: return RGB(0x30D158)
        }
    }
    private var troubled: Bool { pose.ending != .done }

    func draw() {
        switch scene.style {
        case .glow: edgeLight(); glowRest()
        case .drop: edgeLight(); dropRest()
        case .shutter: edgeLight(); shutterRest()
        case .lit: edgeLight(); litPill()
        case .ripple: ripple()
        case .tab: tab()
        case .dot: dot()
        case .trace: trace()
        case .bars: bars()
        case .classic: classic()
        }
    }

    // MARK: - Easing

    static func mix(_ from: Double, _ to: Double, _ amount: Double) -> Double { from + (to - from) * amount }
    /// Where `value` is between `start` and `end`, held at 0 and 1 outside.
    static func part(_ value: Double, _ start: Double, _ end: Double) -> Double {
        PillPose.unit((value - start) / (end - start))
    }
    static func easeOut(_ x: Double) -> Double { 1 - pow(1 - x, 3) }
    static func smooth(_ x: Double) -> Double { x * x * (3 - 2 * x) }
    /// Runs a little past 1 and settles back.
    static func overshoot(_ x: Double) -> Double { 1 + 2.7 * pow(x - 1, 3) + 1.7 * pow(x - 1, 2) }

    private func mix(_ from: Double, _ to: Double, _ amount: Double) -> Double { Self.mix(from, to, amount) }
    private func part(_ start: Double, _ end: Double) -> Double { Self.part(pose.open, start, end) }
    private func ripplePhase(_ index: Int, _ speed: Double) -> Double {
        0.5 + 0.5 * sin(time * speed + Double(index) * 1.7)
    }

    // MARK: - Placing shapes

    private func point(_ u: Double, _ v: Double) -> CGPoint {
        let along = scene.anchor + CGFloat(u) * scale
        let inward = CGFloat(v) * scale
        switch scene.edge {
        case .bottom: return CGPoint(x: along, y: size.height - inward)
        case .top: return CGPoint(x: along, y: inward)
        case .left: return CGPoint(x: inward, y: along)
        case .right: return CGPoint(x: size.width - inward, y: along)
        }
    }

    private func rect(_ u: Double, _ v: Double, _ along: Double, _ deep: Double) -> CGRect {
        let center = point(u, v)
        let width = CGFloat(max(0, flat ? along : deep)) * scale
        let height = CGFloat(max(0, flat ? deep : along)) * scale
        return CGRect(x: center.x - width / 2, y: center.y - height / 2, width: width, height: height)
    }

    private func pillPath(_ rect: CGRect) -> Path {
        Path(roundedRect: rect, cornerRadius: min(rect.width, rect.height) / 2, style: .continuous)
    }

    /// Light spilling inward from the edge, brightest at the edge itself.
    private func shine(_ u: Double, _ along: Double, _ deep: Double, _ color: RGB, _ opacity: Double) {
        guard opacity > 0.004, along > 0, deep > 0 else { return }
        var local = context
        let foot = point(u, 0)
        local.translateBy(x: foot.x, y: foot.y)
        let alongRadius = CGFloat(along / 2) * scale
        let deepRadius = CGFloat(deep) * scale
        local.scaleBy(x: flat ? alongRadius : deepRadius, y: flat ? deepRadius : alongRadius)
        let gradient = Gradient(stops: [
            .init(color: color.color(opacity), location: 0),
            .init(color: color.color(opacity * 0.42), location: 0.45),
            .init(color: color.color(0), location: 1),
        ])
        local.fill(Path(CGRect(x: -1, y: -1, width: 2, height: 2)),
                   with: .radialGradient(gradient, center: .zero, startRadius: 0, endRadius: 1))
    }

    /// A bright line on the edge that fades out at both ends.
    private func line(_ u: Double, _ along: Double, _ thick: Double, _ color: RGB, _ opacity: Double) {
        guard opacity > 0.004, along > 0 else { return }
        let gradient = Gradient(stops: [
            .init(color: color.color(0), location: 0),
            .init(color: color.color(opacity), location: 0.28),
            .init(color: color.color(opacity), location: 0.72),
            .init(color: color.color(0), location: 1),
        ])
        context.fill(Path(rect(u, thick / 2, along, thick)),
                     with: .linearGradient(gradient, startPoint: point(u - along / 2, thick / 2),
                                           endPoint: point(u + along / 2, thick / 2)))
    }

    /// The black body with its thin light rim.
    private func solid(_ path: Path, opacity: Double, shadow: Bool = true) {
        guard opacity > 0.004 else { return }
        var local = context
        local.opacity *= PillPose.unit(opacity)
        if shadow {
            local.drawLayer { layer in
                layer.addFilter(.shadow(color: .black.opacity(dark ? 0.45 : 0.26), radius: 4 * scale, x: 0, y: 2 * scale))
                layer.fill(path, with: .color(Self.bodyFill.color()))
            }
        } else {
            local.fill(path, with: .color(Self.bodyFill.color()))
        }
        local.stroke(path, with: .color(.white.opacity(0.16)), lineWidth: 1)
    }

    private func solid(_ u: Double, _ v: Double, _ along: Double, _ deep: Double, opacity: Double) {
        solid(pillPath(rect(u, v, along, deep).insetBy(dx: 0.5, dy: 0.5)), opacity: opacity)
    }

    /// A rounded bar of flat color, with an optional soft glow around it.
    private func bar(_ u: Double, _ v: Double, _ along: Double, _ deep: Double, _ color: RGB,
                     _ opacity: Double = 1, glow: Double = 0) {
        guard opacity > 0.004 else { return }
        let path = pillPath(rect(u, v, along, deep))
        guard glow > 0 else {
            context.fill(path, with: .color(color.color(opacity)))
            return
        }
        var local = context
        local.opacity *= PillPose.unit(opacity)
        local.addFilter(.shadow(color: color.color(), radius: CGFloat(glow / 2) * scale))
        local.fill(path, with: .color(color.color()))
    }

    // MARK: - Glyphs

    private func lock(_ u: Double, _ v: Double, _ opacity: Double, size: CGFloat = 1, color: RGB = PillArt.glyph) {
        guard opacity > 0.004 else { return }
        let center = point(u, v)
        let unit = scale * size
        let body = CGRect(x: center.x - 4 * unit, y: center.y - 0.8 * unit, width: 8 * unit, height: 5.4 * unit)
        context.fill(Path(roundedRect: body, cornerRadius: unit), with: .color(color.color(opacity)))
        var shackle = Path()
        shackle.move(to: CGPoint(x: center.x - 2.3 * unit, y: center.y - 0.8 * unit))
        shackle.addLine(to: CGPoint(x: center.x - 2.3 * unit, y: center.y - 2.4 * unit))
        shackle.addArc(center: CGPoint(x: center.x, y: center.y - 2.4 * unit), radius: 2.3 * unit,
                       startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
        shackle.addLine(to: CGPoint(x: center.x + 2.3 * unit, y: center.y - 0.8 * unit))
        context.stroke(shackle, with: .color(color.color(opacity)), lineWidth: 1.4 * unit)
    }

    /// A tick when the text is typed, an exclamation mark when it is not.
    private func mark(_ u: Double, _ v: Double, _ opacity: Double, size: CGFloat = 1, color: RGB) {
        guard opacity > 0.004 else { return }
        let center = point(u, v)
        let unit = scale * size
        var path = Path()
        if troubled {
            path.move(to: CGPoint(x: center.x, y: center.y - 5 * unit))
            path.addLine(to: CGPoint(x: center.x, y: center.y + 0.8 * unit))
            path.move(to: CGPoint(x: center.x, y: center.y + 4.6 * unit))
            path.addLine(to: CGPoint(x: center.x, y: center.y + 4.7 * unit))
        } else {
            path.move(to: CGPoint(x: center.x - 5 * unit, y: center.y + 0.3 * unit))
            path.addLine(to: CGPoint(x: center.x - 1.6 * unit, y: center.y + 3.7 * unit))
            path.addLine(to: CGPoint(x: center.x + 4.8 * unit, y: center.y - 3.5 * unit))
        }
        context.stroke(path, with: .color(color.color(opacity)),
                       style: StrokeStyle(lineWidth: 2.4 * unit, lineCap: .round, lineJoin: .round))
    }

    private func spinner(_ v: Double, radius: Double, _ color: RGB, _ opacity: Double) {
        guard opacity > 0.004 else { return }
        var arc = Path()
        arc.addArc(center: point(0, v), radius: CGFloat(radius) * scale, startAngle: .radians(time * 5),
                   endAngle: .radians(time * 5 + 4.2), clockwise: false)
        context.stroke(arc, with: .color(color.color(opacity)),
                       style: StrokeStyle(lineWidth: 2.4 * scale, lineCap: .round))
    }

    // MARK: - Edge light

    private static let lobes: [(u: Double, width: Double, gain: Double, speed: Double, far: Bool)] = [
        (-0.30, 0.62, 0.62, 1.3, true), (0.27, 0.58, 0.70, 1.7, true),
        (-0.10, 0.60, 1.00, 2.3, false), (0.13, 0.50, 0.82, 2.9, false),
    ]

    /// The light that runs along the screen edge while you talk.
    private func edgeLight() {
        let p = pose.open, level = pose.level, clean = pose.clean, done = pose.done
        let run = Self.easeOut(part(0.4, 1))
        let edge = reach
        let live = run * (1 - clean) * (1 - done)
        let strength = dark ? 1.0 : 0.86

        if run > 0 {
            let sway = sin(time * 1.1) * 0.02 * edge
            let length = edge * run * (0.34 + 0.08 * pose.locked + 0.5 * level)
            for lobe in Self.lobes {
                let wobble = 0.72 + 0.28 * sin(time * lobe.speed * 2.1 + lobe.u * 20)
                let center = lobe.u * length + sway + sin(time * lobe.speed) * 0.05 * length
                let width = lobe.width * length * (0.85 + 0.3 * level * wobble) + 20
                let deep = 9 + (42 * level * lobe.gain * wobble + 9) * run
                let shade = lobe.far && !dark ? 0.55 : strength
                shine(center, width, deep, lobe.far ? ink.far : ink.glow, live * shade * (0.3 + 0.34 * level))
            }
            line(sway, length * 1.06, 5, ink.glow, live * 0.75)
            line(sway, length * 0.9, 2.4, ink.core, live)
            if p < 1, done < 0.5 {
                for side in [-1.0, 1.0] {
                    shine(side * length * 0.5, 44, 16, ink.glow, (1 - run) * 0.9)
                    line(side * length * 0.5, 34, 3, ink.core, 1 - run)
                }
            }
        }
        // The flash as the resting pill lets its light out.
        let flash = p < 1 ? exp(-pow((p - 0.5) / 0.13, 2)) : 0
        if flash > 0.02 { shine(0, 90 + 60 * flash, 34 * flash, ink.glow, 0.6 * flash) }

        // Cleaning up: the light gathers and glides to and fro.
        if clean * run > 0.01 {
            let center = sin(time * 4.2) * edge * 0.2
            let width = edge * 0.26
            shine(center, width * 1.1, 24, ink.glow, 0.6 * clean * run * strength)
            line(center, width, 4, ink.glow, clean * run)
            line(center, width * 0.7, 2.4, ink.core, clean * run)
        }
        // Finished: it changes color, opens out, and dims.
        if done > 0.01 {
            let grow = Self.easeOut(PillPose.unit(pose.doneAge / 0.5))
            let fade = (1 - 0.55 * Self.smooth(PillPose.unit((pose.doneAge - 0.5) / 0.9))) * run
            shine(0, edge * mix(0.24, 0.56, grow), mix(10, 26, grow), outcome, 0.6 * done * strength * fade)
            line(0, edge * mix(0.2, 0.52, grow), 4, outcome, done * fade)
        }
        // Hands-free: a lock on a small black disc, so it reads on any wall.
        let badge = pose.locked * live
        if badge > 0.01, scene.style != .lit {
            solid(0, 15, 20, 20, opacity: badge)
            lock(0, 15, badge)
        }
    }

    /// A sliver of light that breathes, draws in, then runs out along the edge.
    private func glowRest() {
        let gather = part(0, 0.4)
        let width = mix(mix(40, 46, breath), 12, Self.smooth(part(0, 0.36)))
        let opacity = 1 - part(0.5, 0.75)
        guard opacity > 0 else { return }
        shine(0, width * 2.1, mix(9, 13, breath) + 12 * gather, restGlow,
              opacity * (0.34 + 0.22 * breath + 0.4 * gather))
        let outline = dark ? Color.black.opacity(0.5 * opacity) : Color.white.opacity(0.7 * opacity)
        let sliver = rect(0, 1.9, width, 3.8)
        let halo = 0.8 * scale
        context.fill(pillPath(sliver.insetBy(dx: -halo, dy: -halo)), with: .color(outline))
        let core = scene.warm ? (dark ? ink.core : ink.glow) : Self.gray
        context.fill(pillPath(sliver), with: .color(core.color(opacity * (0.8 + 0.2 * breath))))
    }

    /// A bead that hops, falls into the edge, and splashes.
    private func dropRest() {
        guard pose.open < 0.46 else { return }
        let fall = part(0, 0.44)
        let hop = 1 - (2.7 * pow(fall, 3) - 1.7 * pow(fall, 2))
        let v = max(-7, mix(-7, 14 + breath * 0.8, hop))
        let stretch = 1 + 0.3 * sin(.pi * fall) * (fall > 0.4 ? 1 : -0.4)
        shine(0, 46, 12 + 8 * fall, restGlow, 0.16 + 0.12 * breath + 0.5 * fall)
        solid(0, v, 13 / stretch, 13 * stretch, opacity: 1)
        bar(0, v, 5.4 + breath * 1.4, 5.4 + breath * 1.4, restBright, 1, glow: 4 + 3 * breath)
    }

    /// A slim pill with light inside. It stretches flat into the edge.
    private func shutterRest() {
        let opacity = 1 - part(0.52, 0.72)
        guard opacity > 0 else { return }
        let spread = Self.easeOut(part(0, 0.62))
        let width = mix(46, 190, spread)
        let deep = mix(9, 2.5, Self.smooth(part(0.1, 0.62)))
        let v = mix(9.5, 1.2, Self.smooth(part(0.06, 0.6)))
        solid(0, v, width, deep, opacity: opacity)
        let scan = scene.warm ? sin(time * 0.9) * 9 * (1 - spread) : 0
        bar(scan, v, mix(15 + 3 * breath, width * 0.86, spread), mix(2.6, 2, spread), restBright,
            opacity * mix(0.85, 1, spread), glow: 3 + 5 * spread)
    }

    /// Keeps a pill while you talk. It springs off the edge and the light runs
    /// out from under it.
    private func litPill() {
        let level = pose.level, clean = pose.clean, done = pose.done
        let spring = Self.overshoot(part(0, 0.74))
        let inside = part(0.4, 0.85)
        let run = Self.easeOut(part(0.4, 1))
        let room = max(0, 1 - clean * 0.42 - done * 0.6)
        let width = mix(38, 34 + 62 * room + 18 * pose.locked, spring)
        let deep = mix(11, 34, spring)
        let v = mix(11, 27, spring)
        solid(0, v, width, deep, opacity: 1)

        let under = run * (0.25 + 0.5 * level) * (1 - done)
        if under > 0.01 {
            let wash = Gradient(colors: [bright.glow.color(0.55 * under), bright.glow.color(0)])
            context.fill(pillPath(rect(0, v, width - 4, deep - 4)),
                         with: .linearGradient(wash, startPoint: point(0, v - deep / 2), endPoint: point(0, v + deep * 0.05)))
        }
        let shift = -9 * pose.locked * inside
        let color = restBright.mixed(with: bright.glow, inside)
        for index in 0..<9 {
            let middle = 1 - abs(Double(index) - 4) / 6.5
            let gap = mix(3.4, mix(6.2, 4, clean), inside)
            let wave = 0.6 + 0.4 * sin(time * 13 + Double(index) * 1.9)
            let sweep = clean * 7 * pow(0.5 + 0.5 * sin(time * 8 - Double(index) * 0.7), 3)
            let tall = mix(2, 3 + 19 * level * middle * wave + sweep, inside)
            let idle = scene.warm ? 0.55 + 0.45 * pow(0.5 + 0.5 * sin(time * 1.8 - Double(index) * 0.55), 2) : 0.7
            bar((Double(index) - 4) * gap + shift, v, mix(1.8, 2.6, inside), tall, color,
                (1 - done * 1.4) * mix(idle, 1, inside))
        }
        lock(width / 2 - 14, v, pose.locked * inside)
        mark(0, v, done > 0.3 ? done * run : 0, size: 1.1, color: outcomeOnBlack)
    }

    // MARK: - The first six

    /// One thick line that ripples with your voice.
    private func ripple() {
        let open = Self.smooth(pose.open), level = pose.level, clean = pose.clean, done = pose.done
        let length = mix(56, 168, open) * mix(1, 0.45, done)
        let base = mix(6, 20, open)
        var path = Path()
        let count = 110
        for index in 0...count {
            let k = Double(index) / Double(count)
            let envelope = pow(sin(.pi * k), 1.6) * open
            let u = (k - 0.5) * length
            let voice = level * 15 * sin(u * 0.13 - time * 7) + level * 6 * sin(u * 0.19 + time * 8)
            let calm = mix(0.8 * sin(u * 0.1 - time * 3), 1.6 * sin(u * 0.2 - time * 6), clean) * (1 - done)
            let next = point(u, base + envelope * (voice + calm))
            if index == 0 { path.move(to: next) } else { path.addLine(to: next) }
        }
        func stroke(_ color: Color, _ width: Double) {
            context.stroke(path, with: .color(color),
                           style: StrokeStyle(lineWidth: CGFloat(width) * scale, lineCap: .round, lineJoin: .round))
        }
        let thick = mix(3, 9, open)
        stroke(.white.opacity(dark ? 0.22 : 0.55), thick + 1.6)
        stroke(RGB(dark ? 0xA1A1A6 : 0x4A5257).mixed(with: Self.bodyFill, open).color(), thick)
        let voiced = bright.glow.mixed(with: RGB(0x6B747A), clean).mixed(with: outcomeOnBlack, done)
        stroke(voiced.color(part(0.3, 0.8)), 2.6)
        if clean > 0.01 {
            let along = (time * 0.7).truncatingRemainder(dividingBy: 1)
            bar((along - 0.5) * length, base, 16, 3, bright.glow, clean * open * sin(.pi * along))
        }
        if pose.locked > 0.01 {
            solid(length / 2 + 12, base, 19, 19, opacity: pose.locked * open)
            lock(length / 2 + 12, base, pose.locked * open)
        }
    }

    /// A tab that slides out of the edge itself.
    private func tab() {
        let open = Self.smooth(pose.open), level = pose.level, clean = pose.clean, done = pose.done
        let length = mix(46, mix(mix(100 + 22 * pose.locked, 70, clean), 40, done), open)
        let deep = mix(5, mix(30, 7, done), open)
        let flare = mix(4, 10, open)
        let corner = min(deep * 0.8, 13)
        let half = length / 2
        let shoulder = min(flare, deep - corner)
        var path = Path()
        path.move(to: point(-half - flare, -2))
        path.addLine(to: point(-half - flare, 0))
        path.addQuadCurve(to: point(-half, shoulder), control: point(-half, 0))
        path.addLine(to: point(-half, deep - corner))
        path.addQuadCurve(to: point(-half + corner, deep), control: point(-half, deep))
        path.addLine(to: point(half - corner, deep))
        path.addQuadCurve(to: point(half, deep - corner), control: point(half, deep))
        path.addLine(to: point(half, shoulder))
        path.addQuadCurve(to: point(half + flare, 0), control: point(half, 0))
        path.addLine(to: point(half + flare, -2))
        path.closeSubpath()
        solid(path, opacity: 1, shadow: false)

        let inside = part(0.45, 0.9)
        let live = inside * (1 - clean) * (1 - done)
        for index in 0..<13 {
            let middle = 1 - abs(Double(index) - 6) / 8
            let tall = 3 + level * 18 * middle * (0.6 + 0.4 * ripplePhase(index, 11))
            bar(-36 - 10 * pose.locked + Double(index) * 6, 5 + tall / 2, 3, tall, bright.glow, live)
        }
        lock(47, 14, pose.locked * live)
        for index in 0..<5 {
            let pulse = 0.25 + 0.75 * pow(0.5 + 0.5 * sin(time * 6 - Double(index) * 0.85), 2)
            bar(Double(index - 2) * 9, 14, 4, 4, Self.glyph, pulse * clean * inside * (1 - done))
        }
        bar(0, 3.5, 20, 3, outcomeOnBlack, done * inside)
        bar(0, 2.5, 12, 2, restBright, 1 - part(0, 0.4))
    }

    /// One small circle that swells as you get louder. Hands-free adds a ring.
    private func dot() {
        let open = Self.smooth(pose.open), level = pose.level, clean = pose.clean, done = pose.done
        let across = mix(10, mix(38, 26, done), open)
        let v = mix(12, mix(27, 21, done), open)
        let inside = part(0.35, 0.8)
        if pose.locked > 0.01 {
            let ring = Path(ellipseIn: rect(0, v, across + 8, across + 8))
            context.stroke(ring, with: .color((dark ? Self.glyph : Self.bodyFill).color(pose.locked * open)),
                           lineWidth: 2.2 * scale)
        }
        solid(0, v, across, across, opacity: 1)
        bar(0, v, 4, 4, restBright, 1 - part(0, 0.4))
        let live = inside * (1 - clean) * (1 - done)
        bar(0, v, 12 + level * 22, 12 + level * 22, bright.glow, 0.32 * live)
        bar(0, v, 8 + level * 17, 8 + level * 17, bright.glow, live)
        spinner(v, radius: 10, bright.glow, clean * inside * (1 - done))
        mark(0, v, done * inside, color: outcomeOnBlack)
    }

    /// A recording trace that scrolls the last few seconds of your voice.
    private func trace() {
        let open = Self.smooth(pose.open), clean = pose.clean, done = pose.done
        let count = PillPose.historyCount
        let full = Double(count) * 3.6 + 18 + 18 * pose.locked
        let dots = 1 - part(0, 0.35)
        for index in 0..<7 {
            bar(Double(index - 3) * 6, 9, 3, 3,
                scene.warm ? RGB(dark ? 0xC3C9CD : 0x4A5257) : Self.gray, dots)
        }
        let v = mix(9, mix(23, 16, done), open)
        let width = mix(46, mix(full, 46, done), open)
        solid(0, v, width, mix(6, mix(34, 16, done), open), opacity: part(0, 0.3))

        let inside = part(0.5, 0.95)
        let start = -full / 2 + 10
        for index in 0..<count {
            let age = Double(index) / Double(count)
            let sweep = (time * 34).truncatingRemainder(dividingBy: Double(count) + 16) - 8
            let dip = 0.75 * exp(-pow(sweep - Double(index), 2) / 18) * clean
            let tall = 2 + pose.history[index] * (1 - dip) * 21
            let u = start + (Double(index) + (1 - pose.slide) * (1 - clean)) * 3.6
            // The body is still growing while the first bars appear.
            guard abs(u) < width / 2 - 5 else { continue }
            bar(u, v, 2, tall, bright.glow.mixed(with: Self.glyph, clean),
                mix(min(1, 0.25 + age), 0.75, clean) * inside * (1 - done))
        }
        lock(full / 2 - 13, v, pose.locked * inside * (1 - done))
        for index in 0..<9 {
            bar(Double(index - 4) * 4, v, 2, 3 + 4 * ripplePhase(index, 0), outcomeOnBlack, done * inside)
        }
    }

    /// Five bars with nothing behind them.
    private func bars() {
        let open = Self.smooth(pose.open), level = pose.level, clean = pose.clean, done = pose.done
        let gains = [0.62, 0.86, 1, 0.8, 0.55]
        let onWall = dark ? bright.glow : ink.core
        let resting = scene.warm ? onWall : Self.gray
        let settled = troubled ? 1.0 : 1 - done
        for index in 0..<5 {
            let talk = 6 + level * 32 * gains[index] * (0.68 + 0.32 * ripplePhase(index, 10))
            let tidy = 6 + 10 * pow(0.5 + 0.5 * sin(time * 6 - Double(index) * 0.8), 3)
            let tall = mix(4, mix(mix(talk, tidy, clean), 6, done), open)
            let wide = mix(4, 6, open)
            let u = Double(index - 2) * mix(8, 10, open), v = mix(10, 27, open)
            let color = resting.mixed(with: onWall, open).mixed(with: outcome, troubled ? done : 0)
            let outline = dark ? Color.black.opacity(0.55 * settled) : Color.white.opacity(0.85 * settled)
            let halo = 1.6 * scale
            context.fill(pillPath(rect(u, v, wide, tall).insetBy(dx: -halo, dy: -halo)), with: .color(outline))
            bar(u, v, wide, tall, color, settled)
        }
        lock(37, 27, pose.locked * open, size: 1.35, color: onWall)
        if !troubled { mark(0, 20, done * open, size: 1.7, color: outcome) }
    }

    /// The original pill, for its picture in Settings.
    private func classic() {
        let open = Self.smooth(pose.open), level = pose.level
        if open < 1 {
            bar(0, 9, 44, 6, RGB(dark ? 0xA1A1A6 : 0x6E6E73), 1 - open)
            bar(0, 9, 4, 4, bright.glow, 1 - open)
        }
        guard open > 0 else { return }
        solid(0, 24, mix(44, 78, open), 36, opacity: open)
        let gains = [0.72, 0.48, 0.88, 0.60, 0.94, 0.52, 0.82]
        bar(-21, 24, 8, 8, bright.glow, open)
        for index in 0..<7 {
            let tall = 4 + level * 12 * gains[index] * (0.8 + 0.2 * ripplePhase(index, 15))
            bar(-6 + Double(index) * 5, 24, 2, tall, bright.glow, open)
        }
    }
}
