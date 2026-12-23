import AppKit
import SwiftUI
import Combine
import AVFoundation
import ApplicationServices
import CoreGraphics

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model: AppModel
    private var statusItem: NSStatusItem!
    private var pill: PillPanelController!
    private var quickNote: QuickNotePanelController!
    private var statusMenuItem: NSMenuItem!
    private var batteryMenuItem: NSMenuItem!
    private var meetingMenuItem: NSMenuItem!
    private var showPillMenuItem: NSMenuItem!
    private var subscriptions = Set<AnyCancellable>()

    override init() {
        let args = CommandLine.arguments
        let preview = args.contains("--preview") || Bundle.main.bundleIdentifier?.hasPrefix("com.undertone.preview") == true
        if let index = args.firstIndex(of: "--socket"), args.indices.contains(index + 1) {
            model = AppModel(socketPath: args[index + 1], previewMode: preview)
        } else { model = AppModel(previewMode: preview) }
        super.init()
    }

    /// The appearance named by `--appearance`, so the capture background
    /// matches the screen instead of guessing.
    private static func requestedAppearance() -> NSAppearance? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "--appearance"),
              arguments.indices.contains(index + 1) else { return nil }
        switch arguments[index + 1].lowercased() {
        case "dark": return NSAppearance(named: .darkAqua)
        case "light": return NSAppearance(named: .aqua)
        default: return nil
        }
    }

    /// Preview only: writes a PNG of the preview window, then quits. The app
    /// draws its own window, so this needs no Screen Recording permission and
    /// makes the light and dark screenshots repeatable.
    private func capturePreview(to path: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            defer { NSApp.terminate(nil) }
            guard let window = NSApp.windows.first(where: { $0.title == "Undertone Preview" }),
                  let view = window.contentView,
                  let content = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: content)
            // cacheDisplay draws the views only, so the window background is
            // added underneath. Without it a dark capture comes out white.
            guard let output = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: content.pixelsWide, pixelsHigh: content.pixelsHigh,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
            // The size must be set before the context is made, or drawing lands
            // in pixel coordinates and fills a quarter of the image.
            output.size = view.bounds.size
            guard let context = NSGraphicsContext(bitmapImageRep: output) else { return }
            let frame = NSRect(origin: .zero, size: view.bounds.size)
            let requested = Self.requestedAppearance() ?? view.effectiveAppearance
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            requested.performAsCurrentDrawingAppearance {
                NSColor.windowBackgroundColor.setFill()
                NSBezierPath.fill(frame)
            }
            // A bitmap context composites with .copy by default, which would
            // punch the transparent parts of the view back out of the fill.
            content.draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1,
                         respectFlipped: true, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
            guard let data = output.representation(using: .png, properties: [:]) else { return }
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(model.previewMode ? .accessory : .regular)
        if CommandLine.arguments.contains("--check-permissions") {
            let microphone: String
            switch AVAudioApplication.shared.recordPermission {
            case .granted: microphone = "granted"
            case .denied: microphone = "denied"
            default: microphone = "not_determined"
            }
            let result: [String: Any] = ["microphone": microphone, "accessibility": AXIsProcessTrusted(), "input_monitoring": CGPreflightListenEventAccess()]
            if let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), let text = String(data: data, encoding: .utf8) { print(text) }
            NSApp.terminate(nil)
            return
        }
        if let index = CommandLine.arguments.firstIndex(of: "--appearance"), CommandLine.arguments.indices.contains(index + 1) {
            switch CommandLine.arguments[index + 1].lowercased() {
            case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
            case "light": NSApp.appearance = NSAppearance(named: .aqua)
            default: break
            }
        }
        if model.previewMode {
            model.openWindow("Undertone Preview") { PreviewView() }
            // `--live-pill` also puts the real floating pill on the screen edge.
            if CommandLine.arguments.contains("--live-pill") { pill = PillPanelController(model: model) }
            // `--height 1500` makes the window tall enough to capture a whole page.
            if let index = CommandLine.arguments.firstIndex(of: "--height"),
               CommandLine.arguments.indices.contains(index + 1),
               let height = Double(CommandLine.arguments[index + 1]) {
                NSApp.windows.first { $0.title == "Undertone Preview" }?
                    .setContentSize(NSSize(width: 1200, height: height))
            }
            if let index = CommandLine.arguments.firstIndex(of: "--capture"),
               CommandLine.arguments.indices.contains(index + 1) {
                capturePreview(to: CommandLine.arguments[index + 1])
            }
            return
        }
        guard RuntimeIdentity.isInstalled(bundlePath: Bundle.main.bundleURL.path,
                                          home: FileManager.default.homeDirectoryForCurrentUser.path) else {
            let alert = NSAlert()
            alert.messageText = "Open the installed Undertone app"
            alert.informativeText = "This is a development copy. Open Undertone from Applications so macOS permissions apply to the correct app."
            alert.addButton(withTitle: "Quit")
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        pill = PillPanelController(model: model)
        quickNote = QuickNotePanelController(model: model)
        model.onQuickNoteToggle = { [weak self] in self?.quickNote.toggle() }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Undertone")
        statusItem.menu = makeMenu()
        model.$statusText.receive(on: RunLoop.main).sink { [weak self] _ in self?.updateStatusItem() }.store(in: &subscriptions)
        model.$engineReady.receive(on: RunLoop.main).sink { [weak self] _ in self?.updateStatusItem() }.store(in: &subscriptions)
        model.$slowerOnBattery.receive(on: RunLoop.main).sink { [weak self] slower in
            self?.batteryMenuItem?.isHidden = !slower
        }.store(in: &subscriptions)
        model.meetings.$state.receive(on: RunLoop.main).sink { [weak self] state in
            self?.updateMeetingMenu(state)
        }.store(in: &subscriptions)
        updateMeetingMenu(model.meetings.state)
        model.$pillHiddenUntil.receive(on: RunLoop.main).sink { [weak self] until in
            self?.showPillMenuItem?.isHidden = until == nil
        }.store(in: &subscriptions)
        model.start()
        showInitialWindow()
    }

    /// Opens setup while a permission is missing. The globe key still running
    /// its system action (stealing fn's bare tap from Undertone's hold-to-talk
    /// key) opens it too, but only once, not on every qualifying launch.
    private func showInitialWindow() {
        guard model.permissionSnapshot.dictationReady else {
            model.showApp(.setup)
            return
        }
        let defaults = UserDefaults.standard
        guard GlobeKeySetting.needsChange, !defaults.bool(forKey: "globeKeyNudgeDismissed") else {
            model.showApp(.timeline)
            return
        }
        defaults.set(true, forKey: "globeKeyNudgeDismissed")
        model.showApp(.setup)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !model.previewMode { model.showApp() }
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if !model.previewMode { model.refreshPermissions() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.stop()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !model.previewMode else { return .terminateNow }
        guard !model.meetings.state.isRecording else {
            model.statusText = "Stop meeting capture before quitting"
            return .terminateCancel
        }
        return .terminateNow
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        model.previewMode
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        // Shown only when something needs attention; see updateStatusItem.
        let status = NSMenuItem(title: model.statusText, action: nil, keyEquivalent: "")
        status.isEnabled = false
        statusMenuItem = status
        menu.addItem(status)
        let battery = NSMenuItem(title: "Slower on battery", action: nil, keyEquivalent: "")
        battery.isEnabled = false
        battery.isHidden = !model.slowerOnBattery
        batteryMenuItem = battery
        menu.addItem(battery)
        menu.addItem(item: "Open Undertone", action: #selector(openTimeline))
        let meeting = NSMenuItem(title: "Record meeting", action: #selector(startMeeting), keyEquivalent: "m")
        meeting.keyEquivalentModifierMask = [.option]
        meeting.target = self
        meetingMenuItem = meeting
        menu.addItem(meeting)
        menu.addItem(item: "Quick note", action: #selector(quickNoteFromMenu), key: "s", modifiers: [.option])
        let showPill = NSMenuItem(title: "Show the pill again", action: #selector(showPill), keyEquivalent: "")
        showPill.target = self
        showPill.isHidden = true
        showPillMenuItem = showPill
        menu.addItem(showPill)
        menu.addItem(.separator())
        menu.addItem(item: "Paste last transcript", action: #selector(insertLast), key: "v", modifiers: [.option, .shift])
        menu.addItem(item: "Undo cleanup", action: #selector(insertRaw), key: "z", modifiers: [.option, .shift])
        menu.addItem(item: "Copy last transcript", action: #selector(copyLast), key: "c", modifiers: [.option, .shift])
        menu.addItem(.separator())
        menu.addItem(item: "Settings…", action: #selector(openSettings), key: ",", modifiers: [.command])
        menu.addItem(item: "Quit Undertone", action: #selector(NSApplication.terminate(_:)), key: "q", modifiers: [.command])
        updateStatusItem()
        return menu
    }

    @objc private func insertLast() { model.insertLast() }
    @objc private func insertRaw() { model.insertLast(raw: true) }
    @objc private func copyLast() { model.copyLast() }
    @objc func openSettings() { model.openSettings() }
    @objc private func showPill() { model.showPillNow() }
    @objc private func openTimeline() { model.showApp(.timeline) }
    @objc private func quickNoteFromMenu() { model.toggleQuickNote() }
    @objc private func startMeeting() {
        switch model.meetings.state {
        case .recording:
            model.showApp(.meetings)
            model.meetings.stop()
        case .idle, .error:
            model.showApp(.meetings)
            model.meetings.start()
        case .starting, .stopping, .summarizing:
            break
        }
    }
}

private extension AppDelegate {
    /// A healthy app does not report on itself: the line appears only while
    /// the engine is not ready.
    func updateStatusItem() {
        statusMenuItem?.title = model.statusText
        statusMenuItem?.isHidden = model.engineReady
    }

    func updateMeetingMenu(_ state: MeetingModel.State) {
        guard let meetingMenuItem else { return }
        switch state {
        case .idle, .error:
            meetingMenuItem.title = "Record meeting"
            meetingMenuItem.isEnabled = true
        case .starting:
            meetingMenuItem.title = "Getting ready to record…"
            meetingMenuItem.isEnabled = false
        case .recording:
            meetingMenuItem.title = "Stop and write notes"
            meetingMenuItem.isEnabled = true
        case .stopping, .summarizing:
            meetingMenuItem.title = "Writing notes…"
            meetingMenuItem.isEnabled = false
        }
    }
}

private extension NSMenu {
    func addItem(item title: String, action: Selector, key: String = "", modifiers: NSEvent.ModifierFlags = []) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key); item.keyEquivalentModifierMask = modifiers; addItem(item)
    }
}
