import AppKit
import ComposableArchitecture
import Disk
import IssueReporting
import SwiftUI

/// Unwrap: Archive Utility's job on the repository's native expanders.
///
/// No window at launch: archives arrive through the app delegate (Finder, `open -a`, the Dock), and the progress
/// window appears only for expansions that take a while. A plain launch asks for archives instead.
@main
struct UnwrapApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    #if DEBUG
    init() {
        // A file system call on the main thread: a runtime warning in Xcode, a failure in the test that made it.
        MainThreadCalls.report { reportIssue("\($0): a file system call on the main thread") }
    }
    #endif

    var body: some Scene {
        Settings {
            SettingsView(commandLine: appDelegate.commandLineStore)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(.menuExpandArchive) {
                    appDelegate.store.send(.chooseArchivesMenuItemSelected(.expand))
                }
                .keyboardShortcut("o")
                Button(.menuInspectArchive) {
                    appDelegate.store.send(.chooseArchivesMenuItemSelected(.inspect))
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
            }
            InspectorCommands(main: appDelegate.mainInspector)
        }
    }
}
