import SwiftUI

@main
struct UndertoneApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    var body: some Scene {
        // An app needs one scene. Settings is a page of the main window, so
        // this one stays empty and ⌘, goes to that page instead.
        Settings { EmptyView() }
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Open Undertone") { delegate.model.showApp(.timeline) }
            }
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { delegate.model.openSettings() }
                    .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}
