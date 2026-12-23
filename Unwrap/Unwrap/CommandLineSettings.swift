import ComposableArchitecture
import Foundation
import IssueReporting

/// Settings' Command Line pane: where the `unwrap` command is linked, and installing, updating, or uninstalling it.
///
/// - The status is read when the pane appears and whenever the app becomes active (Terminal or Homebrew may have
///   changed the link meanwhile).
/// - Installing or uninstalling runs as the user; where the user can't write, again as an administrator (the system's
///   prompt). Dismissing that prompt says nothing; any other failure is shown under the row.
@Feature public struct CommandLineSettings {
    public struct State {
        /// The last install or uninstall's failure, shown until the next one.
        public var failure: CommandLineTool.Failure?
        /// Homebrew links a copy of the command too (in its own folder).
        public var isLinkedByHomebrew = false
        /// Reads the status: the last one asked for is the one shown.
        @StoreTaskID public var statusRead
        /// An install or uninstall is running: the buttons are disabled.
        public var isWorking = false
        /// `nil`: this build has no command (previews), or the status hasn't been read yet.
        public var toolState: CommandLineTool.State?

        public init(
            failure: CommandLineTool.Failure? = nil, isLinkedByHomebrew: Bool = false, isWorking: Bool = false,
            toolState: CommandLineTool.State? = nil
        ) {
            self.failure = failure
            self.isLinkedByHomebrew = isLinkedByHomebrew
            self.isWorking = isWorking
            self.toolState = toolState
        }
    }

    public enum Action {
        /// The app became active: the link may have changed while it wasn't.
        case applicationBecameActive
        case installButtonTapped
        /// The pane came into view.
        case paneAppeared
        case uninstallButtonTapped
        /// Links the command to this copy of the app instead of another one.
        case updateButtonTapped
    }

    @FeatureEnvironment(\.commandLineInstaller) var installer

    public init() {}

    public var body: some Feature {
        Update { state, action in
            switch action {
            case .applicationBecameActive, .paneAppeared:
                readStatus(state)

            case .installButtonTapped, .updateButtonTapped:
                perform(.install, in: &state)

            case .uninstallButtonTapped:
                perform(.uninstall, in: &state)
            }
        }
    }

    /// Reads the status, off the main actor. (An install or uninstall running reads it as it ends.)
    private func readStatus(_ state: State) {
        guard !state.isWorking else { return }
        store.addTask {
            // The one asked for before: `addTask(id:)` leaves it running beside this one.
            store.statusRead.cancel()
            try await withStoreTaskCancellation(id: store.statusRead) {
                let status = await installer.status()
                try Task.checkCancellation()
                try store.modify { $0.refresh(from: status) }
            }
        }
    }

    /// Installs or uninstalls as the user, else (where the user can't write) as an administrator; then reads the
    /// status again, whatever happened.
    private func perform(_ action: CommandLineTool.Action, in state: inout State) {
        guard !state.isWorking else { return }
        state.failure = nil
        state.isWorking = true
        store.addTask {
            // What it finds is about to change.
            store.statusRead.cancel()
            var failure: CommandLineTool.Failure?
            do throws(CommandLineTool.Failure) {
                do throws(CommandLineTool.Failure) {
                    try await installer.perform(action)
                } catch .needsAdministrator {
                    try await installer.performAsAdministrator(action)
                }
            } catch .cancelled {
                // The administrator prompt was dismissed: nothing to say.
            } catch {
                failure = error
            }
            let status = await installer.status()
            try store.modify { state in
                state.isWorking = false
                state.failure = failure
                state.refresh(from: status)
            }
        }
    }
}

extension CommandLineSettings.State {
    mutating func refresh(from status: CommandLineStatus?) {
        toolState = status?.state
        isLinkedByHomebrew = status?.isLinkedByHomebrew ?? false
    }
}

/// Where the command is linked, as the pane shows it.
public struct CommandLineStatus: Equatable, Sendable {
    /// The link in the command folder (/usr/local/bin).
    public var state: CommandLineTool.State
    /// Homebrew's folder links this copy of the command too.
    public var isLinkedByHomebrew: Bool

    public init(state: CommandLineTool.State, isLinkedByHomebrew: Bool) {
        self.state = state
        self.isLinkedByHomebrew = isLinkedByHomebrew
    }
}

/// Links the app's `unwrap` command into the command folder: the boundary between the pane and the file system (and
/// the administrator prompt), so tests control it.
public protocol CommandLineInstaller: Sendable {
    /// `nil` in a build without the command.
    func status() async -> CommandLineStatus?
    /// Installs or uninstalls as the user. Throws `.needsAdministrator` where the user can't write.
    func perform(_ action: CommandLineTool.Action) async throws(CommandLineTool.Failure)
    /// Installs or uninstalls as an administrator (the system's password prompt; `.cancelled` when it's dismissed).
    func performAsAdministrator(_ action: CommandLineTool.Action) async throws(CommandLineTool.Failure)
}

public extension FeatureEnvironmentValues {
    @FeatureEnvironmentEntry(
        liveValue: LiveCommandLineInstaller(tool: .embedded()),
        previewValue: LiveCommandLineInstaller(
            tool: CommandLineTool(tool: URL(filePath: "/Applications/Unwrap.app/Contents/Helpers/unwrap"))
        )
    )
    var commandLineInstaller: any CommandLineInstaller = UnimplementedCommandLineInstaller()
}

/// The app's own command (``CommandLineTool/embedded(in:directory:)``), linked in /usr/local/bin. Everything it does asks
/// the file system: never on the main actor.
public struct LiveCommandLineInstaller: CommandLineInstaller {
    /// `nil` in a build without it.
    private let tool: @Sendable () -> CommandLineTool?

    /// `tool` is found when it's used, not here: the app makes its installer on the main actor.
    public init(tool: @autoclosure @escaping @Sendable () -> CommandLineTool?) {
        self.tool = tool
    }

    @concurrent
    public func status() async -> CommandLineStatus? {
        guard let tool = tool() else { return nil }
        let homebrew = CommandLineTool(tool: tool.tool, directory: CommandLineTool.homebrewDirectory)
        return CommandLineStatus(state: tool.state, isLinkedByHomebrew: homebrew.state == .installed)
    }

    @concurrent
    public func perform(_ action: CommandLineTool.Action) async throws(CommandLineTool.Failure) {
        guard let tool = tool() else { return }
        switch action {
        case .install: try tool.install()
        case .uninstall: try tool.uninstall()
        }
    }

    @concurrent
    public func performAsAdministrator(_ action: CommandLineTool.Action) async throws(CommandLineTool.Failure) {
        try await tool()?.runAsAdministrator(action)
    }
}

struct UnimplementedCommandLineInstaller: CommandLineInstaller {
    func status() async -> CommandLineStatus? {
        reportIssue("UnimplementedCommandLineInstaller.\(#function)")
        return nil
    }

    func perform(_ action: CommandLineTool.Action) async throws(CommandLineTool.Failure) {
        reportIssue("UnimplementedCommandLineInstaller.\(#function)")
    }

    func performAsAdministrator(_ action: CommandLineTool.Action) async throws(CommandLineTool.Failure) {
        reportIssue("UnimplementedCommandLineInstaller.\(#function)")
    }
}
