import Darwin
import Foundation
import Testing
@testable import PTKCore

@Suite struct PortScannerTests {
    @Test func nativeScanPreservesStartTimeThroughKillTarget() throws {
        let listener = try BoundIPv4Socket(isListening: true)
        let expectedStart = try #require(ProcessStartTime.read(pid: Int(getpid())))
        let status = try #require(PortScanner().scan(ports: [listener.port]).first)
        let target = try #require(status.killTarget)
        #expect(target.pid == Int(getpid()))
        #expect(target.identity.startTime == expectedStart)
        #expect(target.identity == status.verifiedIdentity)
        withExtendedLifetime(listener) {}
    }

    @Test func missingStartTimeKeepsPortOpenButDisablesKill() {
        let runner = FakeProcessRunner()
        runner.results["lsof -nP -iTCP -sTCP:LISTEN"] = ProcessRunResult(
            exitCode: 0,
            stdout: """
            COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME
            node 111 me 1u IPv4 0x1 0t0 TCP 127.0.0.1:3000 (LISTEN)
            """
        )
        let statuses = PortScanner(
            connector: FakeSocketConnector(openPorts: [3000]),
            lookup: ProcessLookup(runner: runner, startTime: { _ in nil })
        ).scan(ports: [3000])
        #expect(statuses.first?.isOpen == true)
        #expect(statuses.first?.killTarget == nil)
        #expect(statuses.first?.identityState == .unavailable(.lookupFailed(
            message: ProcessLookupError.processStartTimeUnavailable(pid: 111).description
        )))
    }

    @Test func systemConnectorConnectsToLocalListenerWithinBudget() throws {
        let listener = try BoundIPv4Socket(isListening: true)
        let startedAt = ProcessInfo.processInfo.systemUptime

        let isListening = TCPPortConnector().isListening(
            host: "127.0.0.1",
            port: listener.port,
            timeout: 0.2
        )

        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
        #expect(isListening)
        #expect(elapsed < 0.5)
    }

    @Test func systemConnectorRejectsBoundNonListenerWithinBudget() throws {
        let reservation = try BoundIPv4Socket(isListening: false)
        let startedAt = ProcessInfo.processInfo.systemUptime

        let isListening = TCPPortConnector().isListening(
            host: "127.0.0.1",
            port: reservation.port,
            timeout: 0.05
        )

        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
        #expect(!isListening)
        #expect(elapsed < 0.25)
    }

    @Test func ipv4OnlyListenerIsOpen() {
        let connector = RecordingSocketConnector(openHostsByPort: [3000: ["127.0.0.1"]])

        #expect(connector.isListeningOnLocalhost(port: 3000, timeout: 1))
        #expect(connector.calls.map(\.host) == ["127.0.0.1"])
    }

    @Test func ipv6OnlyListenerIsOpen() {
        let connector = RecordingSocketConnector(openHostsByPort: [3000: ["::1"]])

        #expect(connector.isListeningOnLocalhost(port: 3000, timeout: 1))
        #expect(connector.calls.map(\.host) == ["127.0.0.1", "::1"])
    }

    @Test func dualStackListenerStopsAfterIPv4Success() {
        let connector = RecordingSocketConnector(
            openHostsByPort: [3000: ["127.0.0.1", "::1"]]
        )

        #expect(connector.isListeningOnLocalhost(port: 3000, timeout: 1))
        #expect(connector.calls.map(\.host) == ["127.0.0.1"])
    }

    @Test func ipv6ReceivesOnlyBudgetRemainingAfterIPv4() {
        let clock = ManualProbeClock()
        let connector = RecordingSocketConnector(
            openHostsByPort: [3000: ["::1"]],
            elapsedByHost: ["127.0.0.1": 0.125, "::1": 0.25],
            clock: clock
        )

        let isOpen = connector.isListeningOnLocalhost(
            port: 3000,
            timeout: 1,
            now: { clock.now }
        )
        #expect(isOpen)
        #expect(connector.calls == [
            SocketProbeCall(host: "127.0.0.1", port: 3000, timeout: 0.5),
            SocketProbeCall(host: "::1", port: 3000, timeout: 0.875)
        ])
        #expect(clock.now == 0.375)
    }

    @Test func scanUsesOneSnapshotAndMapsVerifiedIdentity() {
        let runner = FakeProcessRunner()
        runner.results["lsof -nP -iTCP -sTCP:LISTEN"] = ProcessRunResult(
            exitCode: 0,
            stdout: """
            COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME
            node    111 me   1u IPv4 0x1    0t0      TCP 127.0.0.1:3000 (LISTEN)
            vite    222 me   1u IPv6 0x2    0t0      TCP [::1]:3001 (LISTEN)
            """
        )
        runner.results["ps -p 111 -o comm="] = ProcessRunResult(exitCode: 0, stdout: "node\n")
        runner.results["ps -p 222 -o comm="] = ProcessRunResult(exitCode: 0, stdout: "vite\n")
        let connector = RecordingSocketConnector(
            openHostsByPort: [3000: ["127.0.0.1"], 3001: ["::1"]]
        )
        let scanner = PortScanner(
            connector: connector,
            lookup: ProcessLookup(runner: runner, startTime: { _ in fixtureStartTime }),
            timeout: 1
        )

        let statuses = scanner.scan(ports: [3000, 3001])

        #expect(statuses == [
            PortStatus(
                port: 3000,
                isOpen: true,
                identityState: .verified(
                    VerifiedProcessIdentity(pid: 111, processName: "node", startTime: fixtureStartTime)!
                )
            ),
            PortStatus(
                port: 3001,
                isOpen: true,
                identityState: .verified(
                    VerifiedProcessIdentity(pid: 222, processName: "vite", startTime: fixtureStartTime)!
                )
            )
        ])
        #expect(runner.calls.filter { $0.0 == "lsof" }.count == 1)
        #expect(connector.calls.map(\.host) == ["127.0.0.1", "127.0.0.1", "::1"])
    }

    @Test func closedSocketStaysClosedDespiteVerifiedListenerEvidence() {
        let runner = FakeProcessRunner()
        runner.results["lsof -nP -iTCP -sTCP:LISTEN"] = ProcessRunResult(
            exitCode: 0,
            stdout: """
            COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME
            node    111 me   1u IPv4 0x1    0t0      TCP 127.0.0.1:3000 (LISTEN)
            """
        )
        let scanner = PortScanner(
            connector: RecordingSocketConnector(),
            lookup: ProcessLookup(runner: runner, startTime: { _ in fixtureStartTime })
        )

        let status = scanner.scan(ports: [3000])[0]

        #expect(status == PortStatus(port: 3000, isOpen: false, identityState: nil))
        #expect(runner.calls.filter { $0.0 == "lsof" }.count == 1)
        #expect(runner.calls.contains { $0.0 == "ps" } == false)
    }

    @Test func killTargetListsOnlyOtherListeningPortsOfSameProcessIncludingUnwatchedPorts() throws {
        let runner = FakeProcessRunner()
        runner.results["lsof -nP -iTCP -sTCP:LISTEN"] = ProcessRunResult(
            exitCode: 0,
            stdout: """
            node 111 me 1u IPv4 0x1 0t0 TCP 127.0.0.1:3000 (LISTEN)
            node 111 me 2u IPv4 0x2 0t0 TCP 127.0.0.1:9000 (LISTEN)
            node 111 me 3u IPv6 0x3 0t0 TCP [::1]:9000 (LISTEN)
            node 111 me 4u IPv4 0x4 0t0 TCP 192.168.1.10:5432 (LISTEN)
            node 111 me 5u IPv4 0x5 0t0 TCP 127.0.0.1:8080->127.0.0.1:8081 (ESTABLISHED)
            other 222 me 1u IPv4 0x6 0t0 TCP 127.0.0.1:7000 (LISTEN)
            """
        )
        runner.results["ps -p 111 -o comm="] = ProcessRunResult(exitCode: 0, stdout: "node\n")
        let scanner = PortScanner(
            connector: FakeSocketConnector(openPorts: [3000]),
            lookup: ProcessLookup(runner: runner, startTime: { _ in fixtureStartTime })
        )

        let status = try #require(scanner.scan(ports: [3000]).first)
        let target = try #require(status.killTarget)

        #expect(target.otherListeningPorts == [5432, 9000])
    }

    @Test func ambiguousListenersMapSortedPIDsWithoutIdentity() {
        let runner = FakeProcessRunner()
        runner.results["lsof -nP -iTCP -sTCP:LISTEN"] = ProcessRunResult(
            exitCode: 0,
            stdout: """
            COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME
            vite    222 me   1u IPv6 0x2    0t0      TCP [::1]:3000 (LISTEN)
            node    111 me   1u IPv4 0x1    0t0      TCP 127.0.0.1:3000 (LISTEN)
            """
        )
        let scanner = PortScanner(
            connector: RecordingSocketConnector(openHostsByPort: [3000: ["::1"]]),
            lookup: ProcessLookup(runner: runner, startTime: { _ in fixtureStartTime })
        )

        let status = scanner.scan(ports: [3000])[0]

        #expect(status.isOpen)
        #expect(status.identityState == .unavailable(.ambiguousListeners(pids: [111, 222])))
        #expect(status.pid == nil)
        #expect(status.processName == nil)
        #expect(status.killTarget == nil)
    }

    @Test func lookupFailureKeepsSocketOpenWithoutIdentity() {
        let runner = FakeProcessRunner()
        runner.results["lsof -nP -iTCP -sTCP:LISTEN"] = ProcessRunResult(
            exitCode: 1,
            stdout: "",
            stderr: "denied"
        )
        let scanner = PortScanner(
            connector: RecordingSocketConnector(openHostsByPort: [5173: ["::1"]]),
            lookup: ProcessLookup(runner: runner, startTime: { _ in fixtureStartTime })
        )

        let status = scanner.scan(ports: [5173])[0]

        #expect(status.isOpen)
        #expect(status.identityState == .unavailable(.lookupFailed(message: "denied")))
        #expect(status.pid == nil)
        #expect(status.processName == nil)
        #expect(status.killTarget == nil)
    }

}

private final class BoundIPv4Socket {
    let port: UInt16
    private let descriptor: Int32

    init(isListening: Bool) throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw LocalSocketFixtureError.socket(errno) }

        do {
            var loopback = in_addr()
            guard "127.0.0.1".withCString({ inet_pton(AF_INET, $0, &loopback) }) == 1 else {
                throw LocalSocketFixtureError.address
            }
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = 0
            address.sin_addr = loopback

            let bindResult = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                    Darwin.bind(
                        descriptor,
                        sockaddrPointer,
                        socklen_t(MemoryLayout<sockaddr_in>.size)
                    )
                }
            }
            guard bindResult == 0 else { throw LocalSocketFixtureError.bind(errno) }
            if isListening {
                guard Darwin.listen(descriptor, 1) == 0 else {
                    throw LocalSocketFixtureError.listen(errno)
                }
            }

            var boundAddress = sockaddr_in()
            var boundAddressSize = socklen_t(MemoryLayout<sockaddr_in>.size)
            let nameResult = withUnsafeMutablePointer(to: &boundAddress) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                    Darwin.getsockname(descriptor, sockaddrPointer, &boundAddressSize)
                }
            }
            guard nameResult == 0 else { throw LocalSocketFixtureError.name(errno) }

            self.descriptor = descriptor
            port = UInt16(bigEndian: boundAddress.sin_port)
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    deinit {
        Darwin.close(descriptor)
    }
}

private enum LocalSocketFixtureError: Error {
    case socket(Int32)
    case address
    case bind(Int32)
    case listen(Int32)
    case name(Int32)
}

private final class ProcessNameFailingRunner: ProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var storedResults: [String: ProcessRunResult] = [:]

    var results: [String: ProcessRunResult] {
        get { lock.withLock { storedResults } }
        set { lock.withLock { storedResults = newValue } }
    }

    func run(
        _ executable: String,
        arguments: [String],
        timeout: TimeInterval
    ) throws -> ProcessRunResult {
        if executable == "ps" {
            throw ProcessRunnerError.timedOut
        }
        let key = ([executable] + arguments).joined(separator: " ")
        return lock.withLock {
            storedResults[key] ?? ProcessRunResult(
                exitCode: 1,
                stdout: "",
                stderr: "missing fake result"
            )
        }
    }
}

private struct SocketProbeCall: Equatable {
    let host: String
    let port: UInt16
    let timeout: TimeInterval
}

private final class ManualProbeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var storedNow: TimeInterval = 0

    var now: TimeInterval {
        lock.withLock { storedNow }
    }

    func advance(by interval: TimeInterval) {
        lock.withLock {
            storedNow += interval
        }
    }
}

private final class RecordingSocketConnector: SocketConnecting, @unchecked Sendable {
    private let lock = NSLock()
    private let openHostsByPort: [UInt16: Set<String>]
    private let elapsedByHost: [String: TimeInterval]
    private let clock: ManualProbeClock?
    private var storedCalls: [SocketProbeCall] = []

    init(
        openHostsByPort: [UInt16: Set<String>] = [:],
        elapsedByHost: [String: TimeInterval] = [:],
        clock: ManualProbeClock? = nil
    ) {
        self.openHostsByPort = openHostsByPort
        self.elapsedByHost = elapsedByHost
        self.clock = clock
    }

    var calls: [SocketProbeCall] {
        lock.withLock { storedCalls }
    }

    func isListening(host: String, port: UInt16, timeout: TimeInterval) -> Bool {
        lock.withLock {
            storedCalls.append(SocketProbeCall(host: host, port: port, timeout: timeout))
        }

        let elapsed = elapsedByHost[host] ?? 0
        clock?.advance(by: min(elapsed, max(timeout, 0)))
        return openHostsByPort[port]?.contains(host) == true && elapsed <= timeout
    }
}

private let fixtureStartTime = ProcessStartTime(seconds: 1, microseconds: 0)
