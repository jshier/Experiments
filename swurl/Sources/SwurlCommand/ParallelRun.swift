internal import BytesSockets
import Darwin
import FileBytes
import HTTPBytes
import SwurlCore

/// `-Z`: the command line's transfers side by side, and what curl says of them.
///
/// Transfers come from a list in order, each with its own request, output, and tries, prepared by the ``Session`` of its `--next`.
final class ParallelRun: ParallelSupply {
    private let operations: [Swurl], messages: Messages
    /// The command at hand, made when the one before it has no more transfers.
    private var session: Session?, list: Session.TransferList?
    private var nextOperation = 0
    /// The first failure's code, which is the program's.
    private var code: Int32 = 0
    private var meter: ParallelMeter?
    private var hasTransfers = false
    /// What `--skip-existing` left out, told of at the end.
    private var skipped: [(session: Session, item: Session.Item, fileName: [UInt8]?)] = []

    init(_ operations: [Swurl], _ messages: Messages) {
        self.operations = operations
        self.messages = messages
    }

    /// Goes on to the next command's transfers.
    ///
    /// - Returns: Whether there's one.
    private func begin() throws(TransferError) -> Bool {
        guard nextOperation < operations.count else { return false }
        session = try Session(operations[nextOperation], messages, after: session)
        nextOperation += 1
        list = session!.transferList()
        guard list != nil else { throw TransferError(.failedInitialization, "") }
        return true
    }

    func run() -> Int32 {
        // (These are the whole command's.)
        let options = operations[0]
        if let count = options.parallelMax, count < 0 { return refuse("--parallel-max") }
        if let count = options.parallelMaxHost, count < 0 { return refuse("--parallel-max-host") }
        var limits = ParallelLimits()
        // (curl's limits, and what it makes of 0.)
        if let count = options.parallelMax, count > 0 { limits.maximumCount = Swift.min(count, 65535) }
        limits.maximumConnectionsPerHost = Swift.min(options.parallelMaxHost ?? 0, 65535)
        limits.connectsImmediately = options.parallelImmediate
        do { _ = try begin() } catch {
            if !error.message.isEmpty { messages.show(error) }
            return error.code.rawValue
        }
        let first = session!
        limits.ticks = !options.silent && !options.noProgressMeter && !(list!.writesToStandardOutput && first.isTerminal())
        if limits.ticks { meter = ParallelMeter(started: now()) }
        guard let client = ParallelClient(first.client, limits) else {
            messages.error(TransferErrorCode.outOfMemory.rawValue, "Too many open files")
            return TransferErrorCode.outOfMemory.rawValue
        }
        client.run(self)
        if meter != nil {
            meter!.update(ParallelProgress(transfers: [], runningCount: 0, startedCount: client.startedCount), now: now(), isFinal: true)
            writeAll(messages.descriptor, meter!.output)
        }
        for (session, item, fileName) in skipped { session.finish(item, TransferInfo(), nil, fileName) }
        return code
    }

    private func refuse(_ option: String) -> Int32 {
        messages.error("option \(option): expected a positive numerical parameter\nswurl: try 'swurl --help' for more information")
        return 2
    }

    // MARK: The client's questions

    func nextTransfer() -> ParallelNext {
        while true {
            var item: Session.Item
            do {
                guard let next = try list!.next() else {
                    do throws(TransferError) { if try begin() { continue } else { return .none } } catch {
                        if !error.message.isEmpty { messages.show(error) }
                        return stop(error.code.rawValue)
                    }
                }
                item = next
            } catch {
                messages.error(error.code.rawValue, error.message)
                return stop(error.code.rawValue)
            }
            let session = session!
            var fileName: [UInt8]?
            // (Without its file there's no transfer to write about.)
            let etagFile: FileDescriptorOwner?
            do throws(TransferError) { etagFile = try session.openETagFile() } catch {
                // (For curl that's no failure here.)
                continue
            }
            do throws(TransferError) {
                guard var prepared = try session.prepare(&item, &fileName) else {
                    skipped.append((session, item, fileName))
                    continue
                }
                prepared.etagFile = etagFile
                // One meter for all.
                prepared.settings.showsMeter = false
                prepared.settings.showsBar = false
                prepared.transfer.reportsProgress = false
                let url = prepared.url, transfer = prepared.transfer
                hasTransfers = true
                return .transfer(ParallelTransfer(url, transfer, handler: ParallelOutput(item, prepared, session)))
            } catch {
                messages.show(error)
                session.finish(item, TransferInfo(), error, fileName)
                // A URL that can't be asked for is one failed transfer; anything else (a file that isn't there) ends it all, as in curl.
                if error.code == .malformedURL || error.code == .unsupportedProtocol, !session.options.failEarly {
                    if code == 0 { code = error.code.rawValue }
                    continue
                }
                return stop(error.code.rawValue)
            }
        }
    }

    private func stop(_ failure: Int32) -> ParallelNext {
        if code == 0 { code = failure }
        if !hasTransfers { meter = nil }
        return .stop
    }

    func didEnd(_ transfer: ParallelTransfer, failure: TransferError?) -> ParallelVerdict {
        let output = Self.output(of: transfer), isAborted = failure?.code == .abortedByCallback, session = output.session
        let failure = failure ?? session.refusal(transfer.info)
        if !isAborted, let wait = output.tries.next(after: failure, transfer.info, &output.output, session) {
            meter?.startOver()
            transfer.options.request.resumeOffset = output.output.settings.resumeOffset
            session.number(&output.item, output.output.settings.trace)
            return .again(after: wait)
        }
        meter?.add(transfer.info)
        do throws(TransferError) { try session.conclude(failure, transfer.url, transfer.info, &output.output) } catch {
            finish(transfer, error)
            if isAborted { return .done }
            if code == 0 { code = error.code.rawValue }
            // What can't go well for any other either.
            let isFatal = switch error.code {
            case .failedInitialization, .outOfMemory, .badArgument: true
            default: false
            }
            return isFatal || session.options.failEarly ? .stop : .done
        }
        finish(transfer, nil)
        return .done
    }

    func didAbandon(_ transfer: ParallelTransfer) {
        // curl gives these the code that ended the others, and the words it has for that without knowing more.
        let words = switch TransferErrorCode(rawValue: code) {
        case .unsupportedProtocol: "Unsupported protocol"
        case .failedInitialization: "Failed initialization"
        case .malformedURL: "URL using bad/illegal format or missing URL"
        case .couldNotResolveHost: "Could not resolve hostname"
        case .couldNotConnect: "Could not connect to server"
        case .partialFile: "Transferred a partial file"
        case .httpError: "HTTP response code said error"
        case .writeError: "Failed writing received data to disk/application"
        case .readError: "Failed to open/read local data from file/application"
        case .timedOut: "Timeout was reached"
        case .badArgument: "A libcurl function was given a bad argument"
        case .gotNothing: "Server returned nothing (no headers, no data)"
        default: "Transfer aborted due to critical error in another transfer"
        }
        let failure = TransferErrorCode(rawValue: code) ?? .abortedByCallback
        messages.error(failure.rawValue, words)
        finish(transfer, TransferError(failure, words), isShown: true)
    }

    private func finish(_ transfer: ParallelTransfer, _ failure: TransferError?, isShown: Bool = false) {
        let output = Self.output(of: transfer)
        var info = transfer.info
        if let failure { if !isShown { messages.show(failure) } } else { output.session.complete(output.prepared, &output.output, &info) }
        output.prepared.closeUpload()
        output.prepared.etagFile = nil
        output.session.finish(output.item, info, failure, output.output.fileName)
    }

    func tick(_ transfers: ParallelProgress) {
        meter!.update(transfers, now: now())
        writeAll(messages.descriptor, meter!.output)
    }

    private static func output(of transfer: ParallelTransfer) -> ParallelOutput { transfer.handler as! ParallelOutput }
}

/// One transfer's output, where a ``ParallelTransfer`` finds it.
final class ParallelOutput: ParallelHandler {
    let session: Session
    var item: Session.Item
    var prepared: Session.Prepared
    var output: Output
    var tries: Session.Tries

    init(_ item: Session.Item, _ prepared: consuming Session.Prepared, _ session: Session) {
        self.session = session
        self.item = item
        output = Output(prepared.destination, prepared.settings, session.messages)
        self.prepared = prepared
        tries = Session.Tries(session)
    }

    func receiveField(_ field: HTTPFieldView) { output.receiveField(field) }
    func receiveHead(_ head: ResponseHead, bytes: RawSpan) throws(TransferError) -> BodyDisposition { try output.receiveHead(head, bytes: bytes) }
    func receiveBody(_ bytes: RawSpan) throws(TransferError) { try output.receiveBody(bytes) }
    func receiveTrailer(_ field: HTTPFieldView) throws(TransferError) { try output.receiveTrailer(field) }
    func flush() throws(TransferError) { try output.flush() }
    func willConnect(to host: RawSpan, port: UInt16) { output.willConnect(to: host, port: port) }
    func didConnect(_ info: TransferInfo, isReused: Bool) { output.didConnect(info, isReused: isReused) }
    func didOpenTunnel(_ head: RawSpan) { output.didOpenTunnel(head) }
    func didSecure(_ summary: String) { output.didSecure(summary) }
    func didReceiveCertificates(_ certificates: ServerCertificates) { output.didReceiveCertificates(certificates) }
    func willSend(_ head: RawSpan) { output.willSend(head) }
    func didSend(_ info: TransferInfo) { output.didSend(info) }
    func willFollow(_ url: borrowing HTTPURL) { output.willFollow(url) }
    func didFinish(_ info: TransferInfo, keepsConnection: Bool) { output.didFinish(info, keepsConnection: keepsConnection) }
}
