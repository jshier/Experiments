import AppKit
import Disk
import NativeAEA
import SwiftUI

/// The Settings window: macOS's tabs, each with its SF Symbol in the toolbar, and a grouped form in each.
struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") {
                GeneralSettingsView()
            }
            Tab("Compression", systemImage: "archivebox") {
                CompressionSettingsView()
            }
            Tab("Command Line", systemImage: "terminal") {
                CommandLineSettingsView()
            }
        }
        .frame(width: 500)
    }
}

/// A tab's form: grouped, as large as its content (the window takes each tab's height), not scrolling.
private struct SettingsForm<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        Form {
            content
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct GeneralSettingsView: View {
    @AppStorage(LiveWorkspace.revealsExpandedItemsKey) private var revealsExpandedItems = false
    @AppStorage(LiveWorkspace.ignoresQuarantineKey) private var ignoresQuarantine = false

    var body: some View {
        SettingsForm {
            Section {
                Toggle(isOn: $revealsExpandedItems) {
                    Text("Reveal expanded items in the Finder")
                    Text("Selects what each archive expanded to.")
                }
            }
            Section {
                Toggle(isOn: $ignoresQuarantine) {
                    Text("Don't quarantine expanded items")
                    Text("The system won't check apps from downloaded archives.")
                }
            }
        }
    }
}

struct CompressionSettingsView: View {
    @AppStorage(LiveWorkspace.diskCompressionKey) private var diskCompression = DiskCompressionMode.archived.rawValue

    var body: some View {
        SettingsForm {
            Section {
                Picker(selection: $diskCompression) {
                    Text(Self.label(.archived)).tag(DiskCompressionMode.archived.rawValue)
                    Divider()
                    ForEach(DiskCompressionMode.choices, id: \.rawValue) { mode in
                        Text(Self.label(mode)).tag(mode.rawValue)
                    }
                } label: {
                    Text("Compress expanded files")
                    Text("Apple's archives only. Smaller takes longer to expand.")
                }
            }
        }
    }

    /// A choice's name in the picker, from the fastest to the smallest.
    static func label(_ mode: DiskCompressionMode) -> String {
        switch mode {
        case .archived: "As the archive asks"
        case .none: "Don't compress (fastest)"
        case .compressed(.lzbitmap, _): "LZBITMAP (fast)"
        case .compressed(.lzfse, _): "LZFSE (smaller)"
        case .compressed(.lzvn, _): "LZVN"
        case let .compressed(.zlib, level): level == nil || level == 6 ? "zlib (smallest)" : "zlib \(level ?? 6)"
        }
    }
}

/// Installs the `unwrap` command: a link in /usr/local/bin to the copy inside the app.
struct CommandLineSettingsView: View {
    /// The app's tool; `nil` in a build without it (previews).
    private let tool: CommandLineTool?
    @State private var state: CommandLineTool.State?
    @State private var isLinkedByHomebrew = false
    @State private var failure: CommandLineTool.Failure?
    @State private var isWorking = false

    init(tool: CommandLineTool? = .embedded()) {
        self.tool = tool
    }

    var body: some View {
        SettingsForm {
            Section {
                LabeledContent {
                    HStack {
                        switch state {
                        case .notInstalled?:
                            Button("Install") { perform(.install) }
                        case .otherCopy?:
                            Button("Update") { perform(.install) }
                                .help("Link to this copy of Unwrap instead.")
                            Button("Uninstall") { perform(.uninstall) }
                        case .installed?:
                            Button("Uninstall") { perform(.uninstall) }
                        case .occupied?, nil:
                            EmptyView()
                        }
                    }
                    .disabled(isWorking)
                } label: {
                    Text("unwrap command")
                    Text(status)
                }
                if let failure {
                    Text(failure.message)
                        .foregroundStyle(.red)
                }
            } footer: {
                Text("A link in \(CommandLineTool.shownPath(CommandLineTool.defaultDirectory)) to the copy inside Unwrap, so it updates with the app. Installing may ask for an administrator's password.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Section("Examples") {
                Self.example("Expand beside the archive, as Unwrap does", "unwrap Archive.zip")
                Self.example("Extract into a folder", "unwrap -d Folder Archive.7z")
                Self.example("List the contents", "unwrap -l Archive.rar")
                Self.example("Every option", "unwrap --help")
            }
        }
        .onAppear(perform: refresh)
        // Something else may have changed the link meanwhile (Terminal, Homebrew).
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }

    private var status: String {
        let directory = CommandLineTool.shownPath(CommandLineTool.defaultDirectory)
        let homebrewDirectory = CommandLineTool.shownPath(CommandLineTool.homebrewDirectory)
        let homebrew = isLinkedByHomebrew ? " Homebrew also links it in \(homebrewDirectory)." : ""
        return switch state {
        case nil: "Not included in this build."
        case .notInstalled?: isLinkedByHomebrew ? "Installed by Homebrew in \(homebrewDirectory)." : "Not installed."
        case .installed?: "Installed in \(directory).\(homebrew)"
        case .otherCopy?: "Installed in \(directory), linked to another copy of Unwrap.\(homebrew)"
        case .occupied?: "\(directory)/unwrap is another program.\(homebrew)"
        }
    }

    private static func example(_ title: LocalizedStringKey, _ command: String) -> some View {
        LabeledContent(title) {
            Text(verbatim: command)
                .monospaced()
                .textSelection(.enabled)
        }
    }

    private func refresh() {
        state = tool?.state
        if let tool {
            isLinkedByHomebrew = CommandLineTool(tool: tool.tool, directory: CommandLineTool.homebrewDirectory).state == .installed
        }
    }

    /// Installs or uninstalls as the user, else (where the user can't write) as an administrator.
    private func perform(_ action: CommandLineTool.Action) {
        guard let tool else { return }
        failure = nil
        isWorking = true
        Task {
            defer {
                isWorking = false
                refresh()
            }
            do throws(CommandLineTool.Failure) {
                do throws(CommandLineTool.Failure) {
                    switch action {
                    case .install: try tool.install()
                    case .uninstall: try tool.uninstall()
                    }
                } catch .needsAdministrator {
                    try await tool.runAsAdministrator(action)
                }
            } catch .cancelled {
                // The administrator prompt was dismissed: nothing to say.
            } catch {
                failure = error
            }
        }
    }
}

#Preview("Settings") {
    SettingsView()
}

#Preview("Command Line") {
    CommandLineSettingsView(
        tool: CommandLineTool(tool: URL(filePath: "/Applications/Unwrap.app/Contents/Helpers/unwrap"))
    )
    .frame(width: 500)
}
