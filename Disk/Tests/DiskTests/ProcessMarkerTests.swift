import Disk
import Foundation
import Testing

/// Telling a process from one that takes its ID later.
@Suite struct ProcessMarkerTests {
    @Test func `a running process hasn't ended, and one of its ID that started another time has`() throws {
        let own = ProcessMarker.current
        #expect(!own.hasEnded)
        #expect(ProcessMarker(runningWithID: ProcessInfo.processInfo.processIdentifier) == own)
        #expect(ProcessMarker(name: own.name) == own)
        #expect(try #require(ProcessMarker(name: own.name + "0")).hasEnded)
        // Another machine's process isn't this one's to judge.
        #expect(try !#require(ProcessMarker(name: "zzzzzz.1.0")).hasEnded)
    }

    @Test(arguments: ["", "a.b", "a.b.c", "a.1.g", "a.1.2.3"]) func `other names are no markers`(_ name: String) {
        #expect(ProcessMarker(name: name) == nil)
    }
}
