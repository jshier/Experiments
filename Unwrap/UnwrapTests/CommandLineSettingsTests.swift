import BytesTesting
import ComposableArchitecture
import ComposableArchitectureTestSupport
import Foundation
import Synchronization
import Testing
import Unwrap

/// Settings' Command Line pane against a scripted installer: no links made, no administrator prompt.
@Suite(
    .ownThreads(timeLimit: .seconds(5)),
    .transformEnvironment {
        $0.commandLineInstaller = ScriptedInstaller()
    }
)
struct CommandLineSettingsTests {
    @FeatureEnvironment(\.commandLineInstaller, as: ScriptedInstaller.self) var installer

    static let notInstalled = CommandLineStatus(state: .notInstalled, isLinkedByHomebrew: false)
    static let installed = CommandLineStatus(state: .installed, isLinkedByHomebrew: false)
    static let otherCopy = CommandLineStatus(state: .otherCopy("/Volumes/Old/Unwrap.app"), isLinkedByHomebrew: true)

    @Test func `the status is read when the pane appears and when the app becomes active`() async {
        installer.setStatus(Self.notInstalled)
        let store = await TestStoreActor(initialState: CommandLineSettings.State()) {
            CommandLineSettings()
        }
        await store.send(.paneAppeared) {
            $0.toolState = .notInstalled
        }
        // Homebrew linked another copy meanwhile.
        installer.setStatus(Self.otherCopy)
        await store.send(.applicationBecameActive) {
            $0.toolState = .otherCopy("/Volumes/Old/Unwrap.app")
            $0.isLinkedByHomebrew = true
        }
        await store.dismount()
    }

    @Test func `a build without the command says so`() async {
        let store = await TestStoreActor(initialState: CommandLineSettings.State(toolState: .installed)) {
            CommandLineSettings()
        }
        await store.send(.paneAppeared) {
            $0.toolState = nil
        }
        await store.dismount()
    }

    // (The scripted installer answers at once, so each action's work finishes within its send: `isWorking` is set and
    // cleared there.)

    /// Install: as the user, then the status read again.
    @Test func `install links the command`() async {
        installer.setStatus(Self.notInstalled)
        let store = await TestStoreActor(initialState: CommandLineSettings.State(toolState: .notInstalled)) {
            CommandLineSettings()
        }
        installer.setStatus(Self.installed)
        await store.send(.installButtonTapped) {
            $0.toolState = .installed
        }
        #expect(installer.performed == [.install])
        #expect(installer.performedAsAdministrator.isEmpty)
        await store.dismount()
    }

    /// Update (another copy is linked): installs this one over it; uninstall removes the link.
    @Test func `update relinks, uninstall unlinks`() async {
        let store = await TestStoreActor(initialState: CommandLineSettings.State(toolState: .otherCopy("/Old.app"))) {
            CommandLineSettings()
        }
        installer.setStatus(Self.installed)
        await store.send(.updateButtonTapped) {
            $0.toolState = .installed
        }
        installer.setStatus(Self.notInstalled)
        await store.send(.uninstallButtonTapped) {
            $0.toolState = .notInstalled
        }
        #expect(installer.performed == [.install, .uninstall])
        await store.dismount()
    }

    /// Where the user can't write, the same action again as an administrator.
    @Test func `a folder the user can't write asks for an administrator`() async {
        installer.setFailure(.needsAdministrator)
        let store = await TestStoreActor(initialState: CommandLineSettings.State(toolState: .notInstalled)) {
            CommandLineSettings()
        }
        installer.setStatus(Self.installed)
        await store.send(.installButtonTapped) {
            $0.toolState = .installed
        }
        #expect(installer.performed == [.install])
        #expect(installer.performedAsAdministrator == [.install])
        await store.dismount()
    }

    /// Dismissing the administrator prompt says nothing; another failure is shown until the next attempt.
    @Test func `failures show, except a dismissed prompt`() async {
        installer.setStatus(Self.notInstalled)
        installer.setFailure(.needsAdministrator)
        installer.setAdministratorFailure(.cancelled)
        let store = await TestStoreActor(initialState: CommandLineSettings.State(toolState: .notInstalled)) {
            CommandLineSettings()
        }
        await store.send(.installButtonTapped)

        installer.setFailure(.occupied)
        await store.send(.installButtonTapped) {
            $0.failure = .occupied
        }

        installer.setFailure(nil)
        installer.setStatus(Self.installed)
        await store.send(.installButtonTapped) {
            $0.failure = nil
            $0.toolState = .installed
        }
        #expect(installer.performedAsAdministrator == [.install])
        await store.dismount()
    }

    /// While one runs, the buttons do nothing (they're disabled, but a click can land first).
    @Test func `one action at a time`() async {
        let store = await TestStoreActor(initialState: CommandLineSettings.State(isWorking: true, toolState: .notInstalled)) {
            CommandLineSettings()
        }
        await store.send(.installButtonTapped)
        await store.send(.uninstallButtonTapped)
        #expect(installer.performed.isEmpty)
        await store.dismount()
    }
}

/// An installer that answers what the test sets, and records what it was asked to do.
final class ScriptedInstaller: CommandLineInstaller {
    private struct Script {
        var status: CommandLineStatus?
        var failure: CommandLineTool.Failure?
        var administratorFailure: CommandLineTool.Failure?
        var performed: [CommandLineTool.Action] = []
        var performedAsAdministrator: [CommandLineTool.Action] = []
    }

    private let script = Mutex(Script())

    var performed: [CommandLineTool.Action] { script.withLock { $0.performed } }
    var performedAsAdministrator: [CommandLineTool.Action] { script.withLock { $0.performedAsAdministrator } }

    /// `nil`: a build without the command.
    func setStatus(_ status: CommandLineStatus?) {
        script.withLock { $0.status = status }
    }

    /// What acting as the user throws from now on.
    func setFailure(_ failure: CommandLineTool.Failure?) {
        script.withLock { $0.failure = failure }
    }

    /// What acting as an administrator throws from now on.
    func setAdministratorFailure(_ failure: CommandLineTool.Failure?) {
        script.withLock { $0.administratorFailure = failure }
    }

    func status() -> CommandLineStatus? {
        script.withLock { $0.status }
    }

    func perform(_ action: CommandLineTool.Action) throws(CommandLineTool.Failure) {
        let failure = script.withLock {
            $0.performed.append(action)
            return $0.failure
        }
        if let failure { throw failure }
    }

    func performAsAdministrator(_ action: CommandLineTool.Action) async throws(CommandLineTool.Failure) {
        let failure = script.withLock {
            $0.performedAsAdministrator.append(action)
            return $0.administratorFailure
        }
        if let failure { throw failure }
    }
}
