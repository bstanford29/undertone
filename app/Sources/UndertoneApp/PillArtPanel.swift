import AppKit
import SwiftUI

/// Runs the animation for one pill. The level is read every frame instead of
/// being passed in, so the microphone does not rebuild the view.
struct PillArtView: View {
    let scene: PillArtScene
    let level: @MainActor () -> Double
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var motion = PillMotion()

    /// Reduce Motion still shows how loud you are, with nothing traveling.
    private var interval: Double { reduceMotion ? 0.1 : 1.0 / 60 }

    private var paused: Bool {
        scene.pace == .still || (reduceMotion && scene.moment != .talk)
    }

    var body: some View {
        let dark = colorScheme == .dark
        TimelineView(.animation(minimumInterval: interval, paused: paused)) { timeline in
            let pose = motion.advance(to: timeline.date, scene: scene, level: level(), reduceMotion: reduceMotion)
            Canvas { context, size in
                PillArt(context: context, size: size, scene: scene, pose: pose, dark: dark).draw()
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

@MainActor
final class PillArtModel: ObservableObject {
    @Published var scene = PillArtScene(moment: .hidden, pace: .still)
}

private struct PillArtHost: View {
    @ObservedObject var art: PillArtModel
    let level: @MainActor () -> Double

    var body: some View { PillArtView(scene: art.scene, level: level) }
}

/// The window the styles draw in. It covers a long stretch of the edge, so it
/// passes every click through. `PillPanelController` keeps the small panel on
/// top of it for clicks, hover, dragging, words, and VoiceOver.
@MainActor
final class PillArtController {
    private let art = PillArtModel()
    private let panel: OverlayPanel
    /// Holds the drawing, so its layer can breathe without redrawing it.
    private let breather = NSView()
    private let showsPanel: Bool
    private var settle: DispatchWorkItem?
    private var shownFrame: CGRect = .null

    /// Longer than the slowest opening, closing, or fade.
    static let settleTime: TimeInterval = 0.9

    var sceneForTesting: PillArtScene { art.scene }
    var frameForTesting: CGRect { panel.frame }
    var ignoresClicksForTesting: Bool { panel.ignoresMouseEvents }

    init(showsPanel: Bool, level: @escaping @MainActor () -> Double) {
        self.showsPanel = showsPanel
        panel = OverlayPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: true)
        // Under the pill's own panel, so words and buttons draw on top.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 1)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        breather.wantsLayer = true
        let hosting = NSHostingView(rootView: PillArtHost(art: art, level: level))
        hosting.autoresizingMask = [.width, .height]
        hosting.frame = breather.bounds
        breather.addSubview(hosting)
        panel.contentView = breather
    }

    /// The stretch of edge the drawing needs around `nub`, kept on the screen,
    /// and where the pill's middle falls inside it.
    static func layout(nub: CGRect, edge: PillEdge, scale: CGFloat, in screen: CGRect) -> (frame: CGRect, anchor: CGFloat) {
        let extent = edge.isHorizontal ? screen.width : screen.height
        let length = min(extent, PillArt.windowLength * scale)
        let depth = PillArt.depth * scale
        let frame: CGRect
        switch edge {
        case .bottom: frame = CGRect(x: nub.midX - length / 2, y: screen.minY, width: length, height: depth)
        case .top: frame = CGRect(x: nub.midX - length / 2, y: screen.maxY - depth, width: length, height: depth)
        case .left: frame = CGRect(x: screen.minX, y: nub.midY - length / 2, width: depth, height: length)
        case .right: frame = CGRect(x: screen.maxX - depth, y: nub.midY - length / 2, width: depth, height: length)
        }
        let kept = frame.intersection(screen).integral
        return (kept, edge.isHorizontal ? nub.midX - kept.minX : kept.maxY - nub.midY)
    }

    /// Shows `scene` at the edge, or fades it out when its moment is hidden.
    func show(_ next: PillArtScene, nub: CGRect, in screen: CGRect) {
        guard next.style != .classic else {
            hideNow()
            return
        }
        let place = Self.layout(nub: nub, edge: next.edge, scale: next.size.scale, in: screen)
        var scene = next
        scene.anchor = place.anchor
        // A finished settle keeps its slower pace until something changes.
        scene.pace = art.scene.pace
        guard scene != art.scene || place.frame != shownFrame else { return }
        scene.pace = .full
        stopBreathing()
        if shownFrame != place.frame {
            shownFrame = place.frame
            panel.setFrame(place.frame, display: true)
        }
        art.scene = scene
        if showsPanel, scene.moment != .hidden { panel.orderFrontRegardless() }
        scheduleSettle()
    }

    /// Takes the drawing away at once, for a drag or a missing screen.
    func hideNow() {
        settle?.cancel()
        settle = nil
        stopBreathing()
        if art.scene.moment != .hidden || art.scene.pace != .still {
            art.scene.moment = .hidden
            art.scene.pace = .still
        }
        panel.orderOut(nil)
    }

    private static let breathKey = "breath"

    /// Dims and brightens the finished picture for about a minute, then holds
    /// it still. Core Animation runs this outside the app, but macOS still has
    /// to redraw that strip of the screen, so it does not run all day.
    private func startBreathing() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let breath = CABasicAnimation(keyPath: "opacity")
        breath.fromValue = 1
        breath.toValue = 0.6
        breath.duration = 2.1
        breath.autoreverses = true
        breath.repeatCount = 14
        breath.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        breath.preferredFrameRateRange = CAFrameRateRange(minimum: 8, maximum: 20, preferred: 15)
        breather.layer?.add(breath, forKey: Self.breathKey)
    }

    /// Brings the picture back to full strength from wherever the breath was.
    private func stopBreathing() {
        guard let layer = breather.layer, layer.animation(forKey: Self.breathKey) != nil else { return }
        let current = layer.presentation()?.opacity ?? 1
        layer.removeAnimation(forKey: Self.breathKey)
        let back = CABasicAnimation(keyPath: "opacity")
        back.fromValue = current
        back.toValue = 1
        back.duration = 0.12
        layer.add(back, forKey: "wake")
    }

    /// Once the motion is over the drawing stops, so an idle Mac is not
    /// redrawing sixty times a second.
    private func scheduleSettle() {
        settle?.cancel()
        settle = nil
        guard !art.scene.moment.isOpen else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.settle = nil
                self.art.scene.pace = .still
                if self.art.scene.moment == .rest, self.art.scene.warm { self.startBreathing() }
                if self.art.scene.moment == .hidden { self.panel.orderOut(nil) }
            }
        }
        settle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleTime, execute: work)
    }
}
