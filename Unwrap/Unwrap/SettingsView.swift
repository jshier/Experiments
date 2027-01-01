import AppKit
import ComposableArchitecture
import Disk
import NativeAEA
import SwiftUI

/// The Settings window: macOS's tabs, each with its SF Symbol in the toolbar, and a grouped form in each.
struct SettingsView: View {
    let commandLine: StoreOf<CommandLineSettings>

    var body: some View {
        TabView {
            Tab(.settingsGeneralTab, systemImage: "gearshape") {
                GeneralSettingsView()
            }
            Tab(.settingsCompressionTab, systemImage: "archivebox") {
                CompressionSettingsView()
            }
            Tab(.settingsCommandLineTab, systemImage: "terminal") {
                CommandLineSettingsView(store: commandLine)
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
    @AppStorage(LiveWorkspace.openActionKey) private var openAction = OpenAction.expand.rawValue
    @AppStorage(LiveWorkspace.revealsExpandedItemsKey) private var revealsExpandedItems = false
    @AppStorage(LiveWorkspace.ignoresQuarantineKey) private var ignoresQuarantine = false
    @AppStorage(LiveWorkspace.ignoresDatesKey) private var ignoresDates = false
    @AppStorage(MapPalette.usesHDRKey) private var mapUsesHDR = false
    @AppStorage(MapScrolling.actionKey) private var mapScrollAction = MapScrolling.Action.zoom
    @AppStorage(MapScrolling.modifierKey) private var mapScrollModifier = MapScrolling.Modifier.command

    var body: some View {
        SettingsForm {
            Section {
                Picker(selection: $openAction) {
                    Text(.settingsOpeningExpands)
                        .tag(OpenAction.expand.rawValue)
                    Text(.settingsOpeningInspects)
                        .tag(OpenAction.inspect.rawValue)
                } label: {
                    Text(.settingsOpening)
                    Text(.settingsOpeningExplanation)
                }
            }
            Section {
                Toggle(isOn: $revealsExpandedItems) {
                    Text(.settingsReveal)
                    Text(.settingsRevealExplanation)
                }
            }
            Section {
                Toggle(isOn: $ignoresQuarantine) {
                    Text(.settingsNoQuarantine)
                    Text(.settingsNoQuarantineExplanation)
                }
                Toggle(isOn: $ignoresDates) {
                    Text(.settingsNoDates)
                    Text(.settingsNoDatesExplanation)
                }
            }
            Section {
                Toggle(isOn: $mapUsesHDR) {
                    Text(.settingsHighDynamicRange)
                    Text(.settingsHighDynamicRangeExplanation)
                }
            }
            Section {
                Picker(selection: $mapScrollAction) {
                    Text(.settingsScrollingZooms)
                        .tag(MapScrolling.Action.zoom)
                    Text(.settingsScrollingMoves)
                        .tag(MapScrolling.Action.pan)
                } label: {
                    Text(.settingsScrolling)
                    Text(.settingsScrollingExplanation)
                }
                Picker(selection: $mapScrollModifier) {
                    ForEach(MapScrolling.Modifier.allCases, id: \.self) { modifier in
                        Text(modifier.title).tag(modifier)
                    }
                } label: {
                    if mapScrollAction == .zoom {
                        Text(.settingsMoveKey)
                    } else {
                        Text(.settingsZoomKey)
                    }
                    if mapScrollModifier == .control {
                        Text(.settingsControlKeyNote)
                    }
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
                    Text(.settingsCompress)
                    Text(.settingsCompressExplanation)
                }
            }
        }
    }

    /// A choice's name in the picker, from the fastest to the smallest.
    static func label(_ mode: DiskCompressionMode) -> LocalizedStringResource {
        switch mode {
        case .archived: .compressionAsArchived
        case .none: .compressionNone
        case .compressed(.lz4, _): .compressionLz4
        case .compressed(.lzbitmap, _): .compressionLzbitmap
        case .compressed(.lzfse, _): .compressionLzfse
        case .compressed(.lzvn, _): .compressionLzvn
        case let .compressed(.zlib, level):
            level == nil || level == 6 ? .compressionZlibSmallest : .compressionZlibLevel(level: level ?? 6)
        }
    }
}

/// Installs the `unwrap` command: a link in /usr/local/bin to the copy inside the app.
struct CommandLineSettingsView: View {
    let store: StoreOf<CommandLineSettings>

    var body: some View {
        SettingsForm {
            Section {
                LabeledContent {
                    HStack {
                        switch store.toolState {
                        case .notInstalled?:
                            Button(.commandLineInstall) { store.send(.installButtonTapped) }
                        case .otherCopy?:
                            Button(.commandLineUpdate) { store.send(.updateButtonTapped) }
                                .help(Text(.commandLineUpdateHelp))
                            Button(.commandLineUninstall) { store.send(.uninstallButtonTapped) }
                        case .installed?:
                            Button(.commandLineUninstall) { store.send(.uninstallButtonTapped) }
                        case .occupied?, nil:
                            EmptyView()
                        }
                    }
                    .disabled(store.isWorking)
                } label: {
                    Text(.commandLineLabel)
                    Text(status)
                        // Until it's first read, no status, rather than a build without the command.
                        .opacity(store.toolState == nil && store.statusRead.isRunning ? 0 : 1)
                }
                if let failure = store.failure {
                    StatusNote(.critical, failure.message)
                }
            } footer: {
                Text(.commandLineFooter(folder: CommandLineTool.shownPath(CommandLineTool.defaultDirectory)))
                    .textRole(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                Self.example(.commandLineExampleExpand, "unwrap Archive.zip")
                Self.example(.commandLineExampleExtract, "unwrap -d Folder Archive.7z")
                Self.example(.commandLineExampleList, "unwrap -l Archive.rar")
                Self.example(.commandLineExampleHelp, "unwrap --help")
            } header: {
                Text(.commandLineExamples)
            }
        }
        .onAppear { store.send(.paneAppeared) }
        // Something else may have changed the link meanwhile (Terminal, Homebrew).
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            store.send(.applicationBecameActive)
        }
    }

    /// Where the command is installed, as whole sentences (no pieces glued together: word order varies by language).
    private var status: LocalizedStringResource {
        let directory = CommandLineTool.shownPath(CommandLineTool.defaultDirectory)
        let homebrew = CommandLineTool.shownPath(CommandLineTool.homebrewDirectory)
        return switch (store.toolState, store.isLinkedByHomebrew) {
        case (nil, _): .commandLineNotIncluded
        case (.notInstalled?, false): .commandLineNotInstalled
        case (.notInstalled?, true): .commandLineInstalledByHomebrew(homebrew: homebrew)
        case (.installed?, false): .commandLineInstalled(folder: directory)
        case (.installed?, true): .commandLineInstalledAlsoHomebrew(folder: directory, homebrew: homebrew)
        case (.otherCopy?, false): .commandLineOtherCopy(folder: directory)
        case (.otherCopy?, true): .commandLineOtherCopyAlsoHomebrew(folder: directory, homebrew: homebrew)
        case (.occupied?, false): .commandLineOtherProgram(folder: directory)
        case (.occupied?, true): .commandLineOtherProgramAlsoHomebrew(folder: directory, homebrew: homebrew)
        }
    }

    private static func example(_ title: LocalizedStringResource, _ command: String) -> some View {
        LabeledContent {
            Text(verbatim: command)
                .monospaced()
                .textSelection(.enabled)
        } label: {
            Text(title)
        }
    }
}

#Preview("Settings") {
    SettingsView(commandLine: Store(initialState: CommandLineSettings.State()) { CommandLineSettings() })
}

#Preview("Command Line") {
    CommandLineSettingsView(store: Store(initialState: CommandLineSettings.State()) { CommandLineSettings() })
        .frame(width: 500)
}
