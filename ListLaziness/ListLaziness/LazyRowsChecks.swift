import Observation
import Synchronization

/// `LazyRows`' value semantics, laziness, and behavior with Observation, checked without UI: `-Checks YES` (or
/// `./run.sh --checks`) prints PASS or FAIL per check and exits 1 if any failed.
enum LazyRowsChecks {
    @Observable
    final class Model {
        var values = [1, 2, 3]
    }

    @Observable
    final class Person {
        var name: String

        init(name: String) {
            self.name = name
        }
    }

    /// Set from an observation's `onChange`, which may run on any thread.
    final class Flag: Sendable {
        private let state = Mutex(false)
        var isSet: Bool { state.withLock { $0 } }
        func set() { state.withLock { $0 = true } }
    }

    static func run() -> Bool {
        var failures = 0
        func check(_ name: String, _ passed: Bool) {
            print("\(passed ? "PASS" : "FAIL")  \(name)")
            if !passed { failures += 1 }
        }

        // Value semantics: rows and handles keep the base they were made from.
        var array = [10, 20, 30]
        let rows = LazyRows(array)
        let handle = rows[1]
        array[1] = 21
        array.append(40)
        check("a handle keeps its element after the array changes", handle.value == 20)
        check("rows keep their base after the array changes", rows.map(\.value) == [10, 20, 30])
        check("rows made after the change see it", LazyRows(array).map(\.value) == [10, 21, 30, 40])
        var copy = array
        copy[0] = 0
        check("a handle's base is independent of later copies", LazyRows(array)[0].value == 10 && LazyRows(copy)[0].value == 0)

        // Indices other than 0..<count.
        let slice = array[1...]
        let sliceRows = LazyRows(slice)
        check("a slice's rows keep its indices as ids", sliceRows.startIndex == 1 && sliceRows.map(\.id) == [1, 2, 3])
        check("a slice's handle reads its element", sliceRows[2].value == 30)

        // Laziness: walking every handle reads ids and loads nothing.
        var loads = 0
        let loaded = LazyRows(ids: Array(0..<1000)) { id in
            loads += 1
            return id * 2
        }
        let ids = loaded.map(\.id)
        check("walking 1,000 handles loads nothing", ids == Array(0..<1000) && loads == 0)
        check("a handle's value loads its element once", loaded[500].value == 1000 && loads == 1)
        check("reverse and offset walks load nothing", loaded.reversed().first?.id == 999 && loaded.index(0, offsetBy: 10) == 10 && loads == 1)

        // Observation: a body building rows from a model property tracks it; a handle's value doesn't.
        let model = Model()
        let bodyChanged = Flag()
        withObservationTracking {
            _ = LazyRows(model.values).map(\.id)
        } onChange: {
            bodyChanged.set()
        }
        let snapshot = LazyRows(model.values)[0]
        let rowChanged = Flag()
        withObservationTracking {
            _ = snapshot.value
        } onChange: {
            rowChanged.set()
        }
        model.values[0] = 99
        check("rows built from a model's property track it", bodyChanged.isSet)
        check("a handle's value tracks nothing of the model, and keeps its element", !rowChanged.isSet && snapshot.value == 1)
        check("rows built after the change see it", LazyRows(model.values)[0].value == 99)

        // Observable elements: a row reading its element's property tracks only that element.
        let people = [Person(name: "a"), Person(name: "b")]
        let peopleRows = LazyRows(people)
        let firstChanged = Flag()
        let secondChanged = Flag()
        withObservationTracking {
            _ = peopleRows[0].value.name
        } onChange: {
            firstChanged.set()
        }
        withObservationTracking {
            _ = peopleRows[1].value.name
        } onChange: {
            secondChanged.set()
        }
        people[0].name = "c"
        check("an observable element's row tracks that element only", firstChanged.isSet && !secondChanged.isSet)
        check("a handle reaches the same observable element", peopleRows[0].value === people[0] && peopleRows[0].value.name == "c")

        // Sendable where the base and ids are (a compile-time check).
        func requireSendable(_: some Sendable) {}
        requireSendable(rows)
        requireSendable(handle)

        print(failures == 0 ? "all checks passed" : "\(failures) checks failed")
        return failures == 0
    }
}
