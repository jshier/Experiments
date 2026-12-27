import Foundation

// ws-urlsession client PORT SIZE IN-FLIGHT CONNECTIONS: URLSessionWebSocketTask, messages sent one for each that comes.

let numbers = CommandLine.arguments.dropFirst(2).compactMap { Int($0) }
let payload = Data(repeating: 0x61, count: numbers[1])
let configuration = URLSessionConfiguration.ephemeral
// (`Int.max` means none to it.)
configuration.httpMaximumConnectionsPerHost = 2000
let session = URLSession(configuration: configuration)

func receive(_ task: URLSessionWebSocketTask) {
    task.receive { result in
        guard case let .success(.data(data)) = result, data.count == payload.count else { fatalError("\(result)") }
        task.send(.data(payload)) { if let error = $0 { fatalError("\(error)") } }
        receive(task)
    }
}

for _ in 0..<numbers[3] {
    let task = session.webSocketTask(with: URL(string: "ws://127.0.0.1:\(numbers[0])/")!)
    task.maximumMessageSize = 64 << 20
    task.resume()
    for _ in 0..<numbers[2] { task.send(.data(payload)) { if let error = $0 { fatalError("\(error)") } } }
    receive(task)
}

dispatchMain()
