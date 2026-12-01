import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import Ourin

final class RealGhostRaiseOtherInteractionTests: XCTestCase {
    private enum ProbeError: Error {
        case invalid(String)
    }

    private struct Manifest: Decodable {
        let relay: String
        let relaySHA256: String
        let workingParent: String
    }

    private struct Route {
        let exchange: Int
        let source: String
        let target: String
        let targetSpec: String
        let event: String
        let references: [String]
        let sourceScript: String

        init(_ message: [String: Any]) throws {
            guard let exchange = message["exchange"] as? Int,
                  let source = message["source"] as? String,
                  let target = message["target"] as? String,
                  let targetSpec = message["targetSpec"] as? String,
                  let event = message["event"] as? String,
                  let references = message["refs"] as? [String],
                  let sourceScript = message["sourceScript"] as? String,
                  Self.names[source] != nil, Self.names[target] != nil, source != target,
                  references.count <= 12,
                  references.first == "POKER/1.0",
                  references.allSatisfy({ $0.utf8.count <= 512 && $0.rangeOfCharacter(from: .newlines) == nil && !$0.contains("\0") }),
                  (source == "dealer" ? ["OnPoker", "OnPokerNotify"] : ["OnPokerSayHello", "OnPokerAction"]).contains(event),
                  targetSpec == Self.names[target] || (source == "dealer" && targetSpec == "__SYSTEM_ALL_GHOST__") else {
                throw ProbeError.invalid("Unrecognized fixture route")
            }
            self.exchange = exchange
            self.source = source
            self.target = target
            self.targetSpec = targetSpec
            self.event = event
            self.references = references
            self.sourceScript = sourceScript
        }

        static let names = ["dealer": "卓上誘技", "opponent": "盤上の隅っこで"]
        var receiver: String { Self.names[target] ?? "" }
        // Every outgoing opponent script in this fixture replies to an incoming SSTP OnPoker.
        var security: ShioriSecurityContext { source == "opponent" ? .external(origin: nil) : .local }
    }

    private final class Relay: @unchecked Sendable {
        private let process = Process()
        private let output = Pipe()
        private let input = Pipe()
        private let log: FileHandle
        private var buffered = Data()

        init(script: URL, directory: URL) throws {
            let logURL = directory.appendingPathComponent("relay.stderr")
            try Data().write(to: logURL)
            log = try FileHandle(forWritingTo: logURL)
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-B", "-E", "-s", script.path, directory.path]
            process.currentDirectoryURL = directory
            process.environment = ["LANG": "ja_JP.UTF-8", "TZ": "UTC", "HOME": directory.path,
                                   "TMPDIR": directory.path, "PATH": "/usr/bin:/bin"]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = log
            let descriptor = output.fileHandleForReading.fileDescriptor
            let flags = fcntl(descriptor, F_GETFL)
            guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
                throw ProbeError.invalid("Could not configure the relay read pipe")
            }
            try process.run()
        }

        func write(_ message: [String: Any]) throws {
            var frame = try JSONSerialization.data(withJSONObject: message)
            frame.append(0x0a)
            try input.fileHandleForWriting.write(contentsOf: frame)
        }

        func read(timeout: TimeInterval = 20) throws -> [String: Any] {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            let fd = output.fileHandleForReading.fileDescriptor
            var chunk = [UInt8](repeating: 0, count: 8192)
            while true {
                if let end = buffered.firstIndex(of: 0x0a) {
                    let frame = Data(buffered.prefix(upTo: end))
                    buffered.removeSubrange(...end)
                    guard let message = try JSONSerialization.jsonObject(with: frame) as? [String: Any] else {
                        throw ProbeError.invalid("Unknown relay response")
                    }
                    return message
                }
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { throw ProbeError.invalid("Relay timed out") }
                var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = Darwin.poll(&descriptor, 1, Int32(max(1, remaining * 1000)))
                if ready < 0 && errno == EINTR { continue }
                if ready == 0 { continue }
                guard ready > 0 else { throw ProbeError.invalid("Relay poll failed") }
                let count = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                if count < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { continue }
                guard count > 0 else {
                    throw ProbeError.invalid("Relay closed before completing its response")
                }
                buffered.append(contentsOf: chunk.prefix(count))
                guard buffered.count <= 4 * 1024 * 1024 else { throw ProbeError.invalid("Relay response exceeded limit") }
            }
        }

        func close() {
            try? input.fileHandleForWriting.close()
            // An EOF lets the supervisor reap the two isolated processes.
            let deadline = Date().addingTimeInterval(2)
            while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
            if process.isRunning { process.terminate() }
            try? log.close()
        }
    }

    private struct Registry: SstpRoutingRegistry {
        let names: Set<String>
        func matches(id: String?, receiverGhostName: String?) -> Bool { false }
        func hasGhosts() -> Bool { !names.isEmpty }
        func contains(ghostName: String) -> Bool { names.contains(ghostName) }
        func allGhostNames() -> [String] { names.sorted() }
    }

    private struct Host: SstpDispatcherHost {
        func apply(_ effect: SstpUIEffect) { XCTFail("Unexpected host effect \(effect.kind)") }
        func collectFmoRecords() -> [FmoGhostRecord] { XCTFail("FMO access"); return [] }
        func collectCollisionList(params: [String]) -> String { XCTFail("Live collision access"); return "" }
    }

    private struct BreakPolicy: SstpBreakPolicy {
        func isBusy() -> Bool { false }
        func waitWhileBusy() -> Bool { XCTFail("Unexpected playback wait"); return false }
    }

    private final class Transfer: @unchecked Sendable {
        let expectation = XCTestExpectation(description: "Production SSTP transport returned")
        let route: Route
        private let relay: Relay
        private let lock = NSLock()
        private var result: Result<[String: Any], Error>?

        init(route: Route, relay: Relay) {
            self.route = route
            self.relay = relay
        }

        func finish(_ value: Result<[String: Any], Error>) {
            lock.lock()
            result = value
            lock.unlock()
            expectation.fulfill()
        }

        func deliveryResult() throws -> [String: Any] {
            lock.lock()
            defer { lock.unlock() }
            guard let result else { throw ProbeError.invalid("Production transport was never called") }
            return try result.get()
        }

        func dispatch(_ wire: String, waiting: Bool) throws -> (SSTPEventDeliveryResult, [String: Any]) {
            let request = SSTPParser.parseRequest(text: wire)
            guard waiting, request.method == "SEND", request.version == "SSTP/1.1",
                  request.receiverGhostName == route.receiver, request.headerValue("Event") == route.event,
                  request.headerValue("Sender") == "Ourin", request.headerValue("Charset") == "UTF-8",
                  request.headerValue("SecurityLevel") == (route.source == "opponent" ? "external" : nil),
                  request.options.isEmpty,
                  route.references.enumerated().allSatisfy({ request.headerValue("Reference\($0.offset)") == $0.element }),
                  request.headerValue("Reference\(route.references.count)") == nil else {
                throw ProbeError.invalid("Unexpected production SSTP request")
            }
            var edgeFault: Error?
            var workerCalls = 0
            let resolver = ClosureShioriGhostResolver { method, event, refs, headers in
                workerCalls += 1
                do {
                    guard workerCalls == 1, method == "GET", event == self.route.event, refs == self.route.references,
                          headers["ReceiverGhostName"] == self.route.receiver, headers["SecurityLevel"] == "external",
                          headers["SecurityOrigin"] == "null", headers["SenderType"] == "external,sstp" else {
                        throw ProbeError.invalid("Dispatcher did not preserve the received event and external security context")
                    }
                    try self.relay.write(["kind": "workerRequest", "exchange": self.route.exchange, "role": self.route.target,
                                          "method": method, "event": event, "refs": refs, "headers": headers])
                    let response = try self.relay.read()
                    guard response["kind"] as? String == "workerResponse", response["exchange"] as? Int == self.route.exchange,
                          let meta = response["meta"] as? [String: Any], let status = meta["status"] as? Int,
                          [200, 204].contains(status), meta["reported_error"] as? Bool == false else {
                        throw ProbeError.invalid("Worker rejected the SSTP-derived SHIORI request")
                    }
                    // Keep the real SSTP Script response while keeping AppKit and the global EventBridge out of the relay.
                    return .init(status: status, headers: ["Charset": "UTF-8", "ScriptOption": "nodescript"],
                                 value: response["script"] as? String)
                } catch {
                    edgeFault = error
                    return nil
                }
            }
            let response = SSTPDispatcher.dispatchExternal(request: request, securityLocalOnly: false, origin: nil,
                                                           host: Host(), bridge: ShioriBridgeContext(ghostResolver: resolver),
                                                           routingRegistry: Registry(names: Set(Route.names.values)), breakPolicy: BreakPolicy())
            if let edgeFault { throw edgeFault }
            guard workerCalls == 1,
                  let status = GhostManager.parseSSTPResponse(from: Data(response.utf8)), [200, 204].contains(status.statusCode) else {
                throw ProbeError.invalid("SSTP receive outcome did not match the isolated worker")
            }
            let transport = SSTPEventDeliveryResult.response(statusCode: status.statusCode, status: status.status)
            let result: [String: Any] = ["kind": "deliveryResult", "exchange": route.exchange, "status": status.statusCode,
                "wireRequest": wire, "wireResponse": response,
                "script": SSTPParser.parseRequest(text: response).headerValue("Script") ?? "",
                "failureReason": GhostManager.otherGhostFailureReason(for: transport) ?? ""]
            return (transport, result)
        }
    }

    private final class Communicator: SSTPEventCommunicator, @unchecked Sendable {
        private let peer: String
        private let lock = NSLock()
        private var pending: Transfer?

        init(peer: String) { self.peer = peer }
        func runningGhostNames() -> [String] { [peer] }

        func arm(_ transfer: Transfer) {
            lock.lock()
            pending = transfer
            lock.unlock()
        }

        func send(request: String, waitForResponse: Bool) -> SSTPEventDeliveryResult {
            lock.lock()
            let transfer = pending
            pending = nil
            lock.unlock()
            guard let transfer else {
                XCTFail("Unexpected second or unarmed production send")
                return .failure(reason: "unexpected")
            }
            do {
                let (status, result) = try transfer.dispatch(request, waiting: waitForResponse)
                transfer.finish(.success(result))
                return status
            } catch {
                transfer.finish(.failure(error))
                return .failure(reason: "test relay")
            }
        }
    }

    @MainActor
    func testOfficialPokerGhostsThroughActualRaiseOtherAndSSTP() async throws {
        guard let manifestPath = ProcessInfo.processInfo.environment["OURIN_REAL_GHOST_RAISEOTHER_CASE"] else {
            throw XCTSkip("Set OURIN_REAL_GHOST_RAISEOTHER_CASE to the approved isolated relay manifest.")
        }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: scratchURL(manifestPath)))
        let script = try scratchURL(manifest.relay)
        let actualHash = SHA256.hash(data: try Data(contentsOf: script)).map { String(format: "%02x", $0) }.joined()
        guard actualHash == manifest.relaySHA256 else { throw ProbeError.invalid("Unrecognized relay hash") }
        let root = try scratchURL(manifest.workingParent).appendingPathComponent("run-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let base = root.appendingPathComponent("ourin-app-base")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        let previousBase = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = base
        defer { OurinPaths.testBaseOverride = previousBase }
        let defaults = UserDefaults.standard
        let argumentDomain = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var testDefaults = argumentDomain
        testDefaults["OurinResource.__claimedBy"] = "RealGhostRaiseOtherInteractionTests"
        testDefaults["OurinEnableFileLogging"] = false
        defaults.setVolatileDomain(testDefaults, forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(argumentDomain, forName: UserDefaults.argumentDomain) }

        assertMissingReceiverIsRejectedBeforeSHIORI()
        let relay = try Relay(script: script, directory: root)
        defer { relay.close() }
        let isolation = try relay.read()
        guard isolation["kind"] as? String == "isolation", let proof = isolation["gateBeforeLoad"] as? [String: [String: Bool]],
              Set(proof.keys) == Set(Route.names.keys),
              proof.values.allSatisfy({ $0["peerReadDenied"] == true && $0["peerWriteDenied"] == true && $0["hostUnixConnectDenied"] == true }) else {
            throw ProbeError.invalid("Both isolated processes must pass the kernel gate before any dictionary loads")
        }
        let dealer = GhostManager(ghostURL: root.appendingPathComponent("host-dealer"))
        let opponent = GhostManager(ghostURL: root.appendingPathComponent("host-opponent"))
        let dealerTransport = Communicator(peer: try XCTUnwrap(Route.names["opponent"]))
        let opponentTransport = Communicator(peer: try XCTUnwrap(Route.names["dealer"]))
        dealer.sstpEventCommunicator = dealerTransport
        opponent.sstpEventCommunicator = opponentTransport
        defer { dealer.shutdown(); opponent.shutdown() }
        try relay.write(["kind": "start"])

        let engine = SakuraScriptEngine()
        var exchanges = 0
        while true {
            let message = try relay.read(timeout: 30)
            if message["kind"] as? String == "finished" {
                guard message["success"] as? Bool == true else {
                    throw ProbeError.invalid("Poker did not finish: \(message["reason"] ?? "relay failure"), \(root.path)")
                }
                XCTAssertEqual(message["deliveries"] as? Int, exchanges)
                XCTAssertGreaterThan(exchanges, 4)
                try validateReport(try XCTUnwrap(message["report"] as? String), root: root)
                print("Real poker raiseother SSTP evidence: \(root.path)")
                return
            }
            guard message["kind"] as? String == "delivery" else { throw ProbeError.invalid("Unexpected relay frame") }
            let route = try Route(message)
            exchanges += 1
            XCTAssertEqual(route.exchange, exchanges)
            let matching = engine.parse(script: route.sourceScript, expandEnvironment: false).compactMap { token -> [String]? in
                guard case .command("!", let args) = token, args.count >= 3,
                      args[0] == "raiseother", args[1] == route.targetSpec, args[2] == route.event,
                      Array(args.dropFirst(3)) == route.references else { return nil }
                return args
            }
            guard matching.count == 1, let args = matching.first else {
                throw ProbeError.invalid("Production Sakura Script parser did not recognize the isolated raiseother")
            }
            let command = "\\![\(args.joined(separator: ","))]"
            guard engine.parse(script: command, expandEnvironment: false) == [.command(name: "!", args: args)] else {
                throw ProbeError.invalid("The playback input must contain exactly the allowed raiseother command")
            }
            let sender = route.source == "dealer" ? dealer : opponent
            let communicator = route.source == "dealer" ? dealerTransport : opponentTransport
            let transfer = Transfer(route: route, relay: relay)
            communicator.arm(transfer)
            sender.runTranslatedScript(command, security: route.security)
            await fulfillment(of: [transfer.expectation], timeout: 25)
            try relay.write(transfer.deliveryResult())
        }
    }

    private func assertMissingReceiverIsRejectedBeforeSHIORI() {
        let bridge = ShioriBridgeContext(ghostResolver: ClosureShioriGhostResolver { _, _, _, _ in
            XCTFail("A missing SSTP destination must not fall back to any active worker")
            return nil
        })
        let wire = GhostManager.makeSSTPEventRequest(method: "SEND", event: "OnPoker",
                                                     references: ["Reference0": "POKER/1.0"], receiverGhostName: "Missing test ghost")
        let response = SSTPDispatcher.dispatchExternal(request: SSTPParser.parseRequest(text: wire), securityLocalOnly: false,
                                                       origin: nil, host: Host(), bridge: bridge,
                                                       routingRegistry: Registry(names: Set(Route.names.values)), breakPolicy: BreakPolicy())
        XCTAssertEqual(GhostManager.parseSSTPStatusCode(from: Data(response.utf8)), 404)
    }

    private func validateReport(_ path: String, root: URL) throws {
        let reportURL = try scratchURL(path)
        guard reportURL.path.hasPrefix(root.path + "/"),
              let report = try JSONSerialization.jsonObject(with: Data(contentsOf: reportURL)) as? [String: Any],
              let proofs = report["gateBeforeLoad"] as? [String: [String: Bool]], proofs.count == 2,
              proofs.values.allSatisfy({ $0["knownKernelGate"] == true }),
              let sources = report["sourceEvidence"] as? [String: [String: Any]], sources.count == 2,
              sources.values.allSatisfy({ $0["archiveUnchanged"] as? Bool == true && $0["originalUnchanged"] as? Bool == true }),
              let unload = report["unload"] as? [String: Int], unload.values.sorted() == [1, 1],
              let deliveries = report["deliveries"] as? [[String: Any]],
              let round = report["roundResult"] as? [String: Any], let winners = round["winners"] as? [String], !winners.isEmpty,
              let events = report["events"] as? [[String: Any]], events.count > 20 else {
            throw ProbeError.invalid("Incomplete terminal or isolation evidence")
        }
        let kinds = Set(deliveries.compactMap { ($0["refs"] as? [String])?.dropFirst().first })
        XCTAssertTrue(["game_start", "round_start", "hand", "flip", "bet", "round_result"].allSatisfy(kinds.contains))
        XCTAssertTrue(deliveries.contains { $0["from"] as? String == "opponent" && $0["event"] as? String == "OnPokerAction" })
        XCTAssertTrue(deliveries.allSatisfy { $0["sstp"] is [String: Any] })

        let notifications = deliveries.compactMap { delivery -> [String]? in
            guard delivery["event"] as? String == "OnPokerNotify" else { return nil }
            return delivery["refs"] as? [String]
        }
        let initialStacks = try XCTUnwrap(notifications.first { $0.dropFirst().first == "round_start" })
            .dropFirst(3).compactMap { Int($0.split(separator: "\u{1}").last ?? "") }
        let finalStacks = try XCTUnwrap(round["stacks"] as? [String: String]).values.compactMap { Int($0) }
        XCTAssertEqual(initialStacks.count, 2)
        let community = notifications.filter { $0.dropFirst().first == "flip" }.map { Array($0.dropFirst(3)) }
        XCTAssertTrue(zip(community, community.dropFirst()).allSatisfy { next in next.1.starts(with: next.0) })
        if let showdown = notifications.first(where: { $0.dropFirst().first == "show_down" }) {
            XCTAssertEqual(finalStacks.count, 2)
            XCTAssertEqual(initialStacks.reduce(0, +), finalStacks.reduce(0, +))
            XCTAssertEqual(community.map(\.count), [0, 3, 4, 5])
            let publicCards = try XCTUnwrap(community.last)
            let holeCards = showdown.dropFirst(2).flatMap { $0.split(separator: "\u{1}").dropFirst().map(String.init) }
            XCTAssertEqual(Set(publicCards + holeCards).count, 9)
        } else {
            XCTAssertTrue(notifications.contains { $0.dropFirst().first == "bet" && $0.last == "fold" })
            XCTAssertEqual(finalStacks.count, 1)
            XCTAssertLessThanOrEqual(finalStacks.reduce(0, +), initialStacks.reduce(0, +))
        }
    }

    private func scratchURL(_ path: String) throws -> URL {
        guard path.hasPrefix("/"), let physicalPath = path.withCString({ realpath($0, nil) }) else {
            throw ProbeError.invalid("Fixture path must exist and be absolute")
        }
        defer { free(physicalPath) }
        // Foundation abbreviates physical /private/tmp URLs to their /tmp alias.
        let canonical = String(cString: physicalPath)
        guard canonical.hasPrefix("/private/tmp/") else {
            throw ProbeError.invalid("Fixture paths must be within /private/tmp")
        }
        return URL(fileURLWithPath: canonical)
    }
}
