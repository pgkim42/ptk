import Foundation
import AppKit
import Testing
@testable import PTKApp
@testable import PTKCore

@MainActor
@Suite(.serialized) struct MenuBarControllerTests {
    @Test func refreshRunsPortAndServiceWorkersAndPublishesAsynchronously() async {
        let settings = AppSettings(store: InMemorySettingsStore())
        settings.watchedPortsExpression = "3000,3001"
        let controller = MenuBarController(
            settings: settings,
            portScanWorker: { ports in
                ports.map { PortStatus(port: $0, isOpen: true) }
            },
            serviceSnapshotWorker: { _ in
                ServiceSnapshot(statuses: [
                    ServiceStatus(name: "Docker", detail: "Daemon", state: .running)
                ])
            }
        )

        controller.performRefresh()

        #expect(controller.viewModel.isRefreshing)
        #expect(await eventually {
            !controller.viewModel.isRefreshing
        })
        #expect(controller.viewModel.openPorts.map(\.port) == [3000, 3001])
        #expect(controller.viewModel.serviceStatuses.map(\.name) == ["Docker"])
    }

    @Test(arguments: [true, false])
    func timerRefreshesFastMonitorWhileOtherMonitorIsStillRunning(holdServices: Bool) async throws {
        let blocked = DispatchSemaphore(value: 0)
        let portCalls = LockedBox(0)
        let serviceCalls = LockedBox(0)
        let settings = AppSettings(store: InMemorySettingsStore())
        settings.watchedPortsExpression = "3000"
        let controller = MenuBarController(
            settings: settings,
            portScanWorker: { _ in
                portCalls.withValue { $0 += 1 }
                let sample = portCalls.value
                if !holdServices && sample == 1 { blocked.wait() }
                return [PortStatus(port: 3000, isOpen: true, pid: sample, processName: "node", startTime: fixtureStartTime)]
            },
            serviceSnapshotWorker: { _ in
                serviceCalls.withValue { $0 += 1 }
                let sample = serviceCalls.value
                if holdServices && sample == 1 { blocked.wait() }
                return ServiceSnapshot(statuses: [ServiceStatus(name: "Docker", detail: "\(sample)", state: .running)])
            }
        )
        defer {
            blocked.signal()
            controller.stop()
        }
        let selector = NSSelectorFromString("timerFired:")
        try #require(controller.responds(to: selector))
        let tick = Timer(timeInterval: 1, repeats: false) { _ in }
        let slowCalls = holdServices ? serviceCalls : portCalls
        func fastResult() -> Int? {
            if holdServices { return controller.viewModel.openPorts.first?.pid }
            return controller.viewModel.serviceStatuses.first.flatMap { Int($0.detail) }
        }
        controller.performRefresh()
        try #require(await eventually { slowCalls.value == 1 && fastResult() == 1 })

        for expected in 2...3 {
            _ = controller.perform(selector, with: tick)
            #expect(await eventually(timeout: 0.25) { fastResult() == expected })
        }

        #expect(slowCalls.value == 1)
        blocked.signal()
        #expect(await eventually {
            if holdServices { return controller.viewModel.serviceStatuses.first?.detail == "1" }
            return controller.viewModel.openPorts.first?.pid == 1
        })
    }

    @Test func newerGenerationPublishesBeforeStaleGenerationWithoutRegression() {
        let settings = AppSettings(store: InMemorySettingsStore())
        settings.watchedPortsExpression = "3000"
        let controller = MenuBarController(
            settings: settings,
            portScanWorker: { _ in [] },
            serviceSnapshotWorker: { _ in ServiceSnapshot(statuses: []) }
        )
        defer { controller.stop() }

        controller.performRefresh()
        controller.performRefresh()

        #expect(controller.newestRequestedGenerationForTesting == 2)
        #expect(controller.activeGenerationsForTesting == [1, 2])
        #expect(controller.pendingGenerationForTesting == nil)

        let newestPortStatuses = [
            PortStatus(port: 4000, isOpen: true, pid: 400, processName: "new", startTime: fixtureStartTime)
        ]
        let newestServiceStatuses = [
            ServiceStatus(name: "Newest", detail: "Current", state: .running)
        ]
        let newestDockerRows = [
            DockerContainerPortRow(id: "new", name: "new", detail: "4000 -> 4000")
        ]
        controller.settlePortForTesting(generation: 2, statuses: newestPortStatuses)
        #expect(controller.viewModel.isRefreshing)
        controller.settleServiceForTesting(
            generation: 2,
            snapshot: ServiceSnapshot(
                statuses: newestServiceStatuses,
                dockerContainerRows: newestDockerRows
            )
        )

        #expect(!controller.viewModel.isRefreshing)
        #expect(controller.activeGenerationsForTesting == [1])
        let acceptedStatuses = controller.viewModel.statuses
        let acceptedError = controller.viewModel.errorMessage
        let acceptedHistory = controller.viewModel.recentPortChanges
        let acceptedMenuContent = controller.viewModel.menuBarStatusContent
        let acceptedServiceStatuses = controller.viewModel.serviceStatuses
        let acceptedDockerRows = controller.viewModel.dockerContainerRows

        controller.settlePortForTesting(
            generation: 1,
            statuses: [
                PortStatus(
                    port: 3000,
                    isOpen: true,
                    pid: 300,
                    processName: "stale",
                    startTime: fixtureStartTime,
                    message: "stale port error"
                )
            ]
        )
        controller.settleServiceForTesting(
            generation: 1,
            snapshot: ServiceSnapshot(
                statuses: [
                    ServiceStatus(name: "Stale", detail: "Old", state: .stopped)
                ],
                dockerContainerRows: [
                    DockerContainerPortRow(id: "old", name: "old", detail: "3000 -> 3000")
                ]
            )
        )
        controller.settlePortErrorForTesting(
            generation: 1,
            errorMessage: "duplicate stale port error"
        )
        controller.settleServiceErrorForTesting(
            generation: 1,
            errorMessage: "duplicate stale service error"
        )

        #expect(!controller.viewModel.isRefreshing)
        #expect(controller.activeGenerationsForTesting.isEmpty)
        #expect(controller.viewModel.statuses == acceptedStatuses)
        #expect(controller.viewModel.errorMessage == acceptedError)
        #expect(controller.viewModel.recentPortChanges == acceptedHistory)
        #expect(controller.viewModel.menuBarStatusContent == acceptedMenuContent)
        #expect(controller.viewModel.serviceStatuses == acceptedServiceStatuses)
        #expect(controller.viewModel.dockerContainerRows == acceptedDockerRows)
    }
    @Test func latestPendingRefreshReplacesEarlierPendingRefreshBeforeStarting() {
        let controller = MenuBarController(
            settings: AppSettings(store: InMemorySettingsStore()),
            portScanWorker: { _ in [] },
            serviceSnapshotWorker: { _ in ServiceSnapshot(statuses: []) }
        )
        defer { controller.stop() }

        controller.performRefresh()
        controller.performRefresh()
        controller.performRefresh()
        controller.performRefresh()

        #expect(controller.newestRequestedGenerationForTesting == 4)
        #expect(controller.activeGenerationsForTesting == [1, 2])
        #expect(controller.pendingGenerationForTesting == 4)

        controller.settlePortForTesting(generation: 1, statuses: [])
        controller.settleServiceForTesting(generation: 1, snapshot: ServiceSnapshot(statuses: []))

        #expect(controller.activeGenerationsForTesting == [2, 4])
        #expect(controller.pendingGenerationForTesting == nil)

        controller.settlePortForTesting(generation: 2, statuses: [])
        controller.settleServiceForTesting(generation: 2, snapshot: ServiceSnapshot(statuses: []))
        controller.settlePortForTesting(generation: 4, statuses: [])
        controller.settleServiceForTesting(generation: 4, snapshot: ServiceSnapshot(statuses: []))

        #expect(!controller.viewModel.isRefreshing)
        #expect(controller.activeGenerationsForTesting.isEmpty)
    }

    @Test func stopClearsRefreshOwnershipAndPreventsLatePublication() {
        let settings = AppSettings(store: InMemorySettingsStore())
        settings.watchedPortsExpression = "3000"
        let controller = MenuBarController(
            settings: settings,
            portScanWorker: { _ in [PortStatus(port: 3000, isOpen: true)] },
            serviceSnapshotWorker: { _ in
                ServiceSnapshot(statuses: [
                    ServiceStatus(name: "Late", detail: "Late", state: .running)
                ])
            }
        )

        controller.performRefresh()
        controller.performRefresh()
        controller.performRefresh()

        #expect(controller.newestRequestedGenerationForTesting == 3)
        #expect(controller.activeGenerationsForTesting == [1, 2])
        #expect(controller.pendingGenerationForTesting == 3)

        controller.stop()
        #expect(!controller.viewModel.isRefreshing)
        #expect(controller.newestRequestedGenerationForTesting == nil)
        #expect(controller.activeGenerationsForTesting.isEmpty)
        #expect(controller.pendingGenerationForTesting == nil)

        controller.settlePortForTesting(
            generation: 1,
            statuses: [PortStatus(port: 3000, isOpen: true)]
        )
        controller.settleServiceForTesting(
            generation: 1,
            snapshot: ServiceSnapshot(statuses: [
                ServiceStatus(name: "Late", detail: "Late", state: .running)
            ])
        )
        #expect(controller.viewModel.statuses.isEmpty)
        #expect(controller.viewModel.serviceStatuses.isEmpty)
        controller.performRefresh()
        #expect(controller.viewModel.statuses.isEmpty)
    }

    @Test func killSuccessAndFailureEachTriggerExactlyOneKillRefresh() async {
        for failureMessage in [String?.none, "denied"] {
            let refreshCalls = LockedBox(0)
            let controller = MenuBarController(
                settings: AppSettings(store: InMemorySettingsStore()),
                portScanWorker: { _ in
                    refreshCalls.withValue { $0 += 1 }
                    return []
                },
                serviceSnapshotWorker: { _ in ServiceSnapshot(statuses: []) },
                killWorker: { _ in
                    if let failureMessage {
                        throw TestFailure(failureMessage)
                    }
                }
            )
            controller.viewModel.requestKill(KillTarget(port: 3000, pid: 100, processName: "node", startTime: fixtureStartTime))
            controller.viewModel.confirmKill()

            #expect(await eventually { !controller.viewModel.isTerminatingProcess })
            #expect(await eventually { controller.lastRefreshTriggerForTesting == .kill })
            #expect(await eventually { !controller.viewModel.isRefreshing })
            #expect(refreshCalls.value == 1)
            #expect(controller.lastRefreshTriggerForTesting == .kill)
            #expect(controller.viewModel.killErrorMessage == failureMessage)
            #expect(controller.viewModel.killStatusMessage == (failureMessage == nil ? "포트 3000 해제 확인" : nil))
        }
    }

    @Test func killInProgressRejectsASecondConfirmationTarget() async {
        let gate = KillWorkerGate()
        let killCalls = LockedBox(0)
        let controller = MenuBarController(
            settings: AppSettings(store: InMemorySettingsStore()),
            portScanWorker: { _ in [] },
            serviceSnapshotWorker: { _ in ServiceSnapshot(statuses: []) },
            killWorker: { _ in
                killCalls.withValue { $0 += 1 }
                gate.waitUntilOpened()
            }
        )
        defer {
            gate.open()
            controller.stop()
        }

        controller.viewModel.requestKill(KillTarget(port: 3000, pid: 100, processName: "node", startTime: fixtureStartTime))
        controller.viewModel.confirmKill()
        #expect(await eventually { killCalls.value == 1 && controller.viewModel.isTerminatingProcess })
        #expect(controller.viewModel.killStatusMessage == "포트 3000 종료 처리 중…")

        controller.viewModel.requestKill(KillTarget(port: 5173, pid: 200, processName: "vite", startTime: fixtureStartTime))

        #expect(controller.viewModel.killConfirmationTarget == nil)
        #expect(killCalls.value == 1)
        gate.open()
        #expect(await eventually { !controller.viewModel.isTerminatingProcess })
        #expect(controller.viewModel.killStatusMessage == "포트 3000 해제 확인")
    }

    @Test func cancellingConfirmationDoesNotInvokeProductionKillWorker() {
        let killCalls = LockedBox(0)
        let controller = MenuBarController(
            settings: AppSettings(store: InMemorySettingsStore()),
            portScanWorker: { _ in [] },
            serviceSnapshotWorker: { _ in ServiceSnapshot(statuses: []) },
            killWorker: { _ in killCalls.withValue { $0 += 1 } }
        )
        defer { controller.stop() }

        controller.viewModel.requestKill(KillTarget(port: 3000, pid: 100, processName: "node", startTime: fixtureStartTime))
        controller.viewModel.cancelKill()

        #expect(controller.viewModel.killConfirmationTarget == nil)
        #expect(!controller.viewModel.isTerminatingProcess)
        #expect(killCalls.value == 0)
    }

    @Test func pendingConfirmationCannotSwitchToAnotherProcess() async {
        let terminatedPorts = LockedBox([UInt16]())
        let controller = MenuBarController(
            settings: AppSettings(store: InMemorySettingsStore()),
            portScanWorker: { _ in [] },
            serviceSnapshotWorker: { _ in ServiceSnapshot(statuses: []) },
            killWorker: { target in terminatedPorts.withValue { $0.append(target.port) } }
        )
        defer { controller.stop() }
        let first = KillTarget(port: 3000, pid: 100, processName: "node", startTime: fixtureStartTime)
        let second = KillTarget(port: 5173, pid: 200, processName: "vite", startTime: fixtureStartTime)

        controller.viewModel.requestKill(first)
        controller.viewModel.requestKill(second)
        controller.viewModel.confirmKill()

        #expect(await eventually { !controller.viewModel.isTerminatingProcess })
        #expect(terminatedPorts.value == [3000])
    }

    @Test func stoppingDuringObservationCancelsWorkerAndClearsStatus() async {
        let started = LockedBox(false)
        let cancelled = LockedBox(false)
        let controller = MenuBarController(
            settings: AppSettings(store: InMemorySettingsStore()),
            portScanWorker: { _ in [] },
            serviceSnapshotWorker: { _ in ServiceSnapshot(statuses: []) },
            killWorker: { _ in
                started.withValue { $0 = true }
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch {
                    cancelled.withValue { $0 = true }
                    throw error
                }
            }
        )
        defer { controller.stop() }
        controller.viewModel.requestKill(KillTarget(
            port: 3000, pid: 100, processName: "node", startTime: fixtureStartTime
        ))
        controller.viewModel.confirmKill()
        #expect(await eventually { started.value })
        controller.stop()
        #expect(await eventually { cancelled.value })
        #expect(!controller.viewModel.isTerminatingProcess)
        #expect(controller.viewModel.killStatusMessage == nil)
        #expect(controller.viewModel.killErrorMessage == nil)
        #expect(controller.lastRefreshTriggerForTesting != .kill)
    }

    @Test func settingsDraftChangesAreDiscardedWithoutSave() throws {
        let store = InMemorySettingsStore()
        let settings = AppSettings(store: store)
        try settings.saveCustomPortProfile(title: "Original", expression: "3000")
        try settings.saveCustomServiceEndpoint(name: "Search", port: 19200)
        settings.theme = .system
        let viewModel = makeViewModel(settings: settings)

        var draft = viewModel.makeSettingsDraft()
        draft.theme = .dark
        draft.customPortProfiles = try viewModel.addingCustomProfile(
            title: "Temporary",
            expression: "5173",
            to: draft.customPortProfiles
        )
        draft.customPortProfiles.removeAll { $0.title == "Original" }
        draft.customServiceEndpoints.removeAll()

        let reloaded = AppSettings(store: store)
        #expect(reloaded.theme == .system)
        #expect(try reloaded.loadCustomPortProfiles().map(\.title) == ["Original"])
        #expect(try reloaded.loadCustomServiceEndpoints().map(\.name) == ["Search"])
    }

    @Test func customServiceAdditionRejectsBuiltInDatabasePort() {
        let viewModel = makeViewModel(settings: AppSettings(store: InMemorySettingsStore()))

        #expect(throws: AppSettingsError.builtInServicePort(5432)) {
            try viewModel.addingCustomServiceEndpoint(
                name: "Local PostgreSQL",
                portText: "5432",
                to: []
            )
        }
    }

    @Test func settingsSaveReportsBuiltInPortAsCustomServiceError() {
        let viewModel = makeViewModel(settings: AppSettings(store: InMemorySettingsStore()))
        var draft = viewModel.makeSettingsDraft()
        draft.customServiceEndpoints = [DatabaseEndpoint(name: "Local PostgreSQL", port: 5432)]

        do {
            try viewModel.saveSettingsDraft(draft)
            Issue.record("Built-in service port must be rejected.")
        } catch let SettingsDraftSaveError.customServices(error) {
            #expect(error as? AppSettingsError == .builtInServicePort(5432))
        } catch {
            Issue.record("Built-in service port used the wrong settings error.")
        }
    }

    @Test(arguments: [false, true])
    func invalidStoredWatchedPortsCanBeRepaired(usingProfile: Bool) throws {
        let settings = AppSettings(store: InMemorySettingsStore())
        settings.watchedPortsExpression = "3000-broken"
        var committedPorts: [(Set<UInt16>, Set<UInt16>)] = []
        var refreshCount = 0
        let viewModel = PortMonitorViewModel(
            settings: settings,
            onRefresh: {},
            onSettingsRefresh: { refreshCount += 1 },
            onWatchedPortsCommitted: { committedPorts.append(($0, $1)) }
        )

        if usingProfile {
            try viewModel.applyProfileOption(
                PortProfileOption(id: "repair", title: "API", expression: "8080")
            )
        } else {
            var draft = viewModel.makeSettingsDraft()
            draft.portExpression = "8080"
            try SettingsSheetActions(viewModel: viewModel, onDismiss: {}).save(draft)
        }

        #expect(settings.watchedPortsExpression == "8080")
        #expect(viewModel.portExpression == "8080")
        #expect(refreshCount == 1)
        #expect(committedPorts.count == 1)
        #expect(committedPorts.first?.0 == Set<UInt16>())
        #expect(committedPorts.first?.1 == Set<UInt16>([8080]))
    }

    @Test(arguments: [false, true])
    func invalidReplacementDoesNotCommitOrRefresh(usingProfile: Bool) {
        let settings = AppSettings(store: InMemorySettingsStore())
        settings.watchedPortsExpression = "3000"
        var refreshCount = 0
        var commitCount = 0
        let viewModel = PortMonitorViewModel(
            settings: settings,
            onRefresh: {},
            onSettingsRefresh: { refreshCount += 1 },
            onWatchedPortsCommitted: { _, _ in commitCount += 1 }
        )

        #expect(throws: (any Error).self) {
            if usingProfile {
                try viewModel.applyProfileOption(
                    PortProfileOption(id: "invalid", title: "Invalid", expression: "broken")
                )
            } else {
                var draft = viewModel.makeSettingsDraft()
                draft.portExpression = "broken"
                draft.theme = .dark
                try viewModel.saveSettingsDraft(draft)
            }
        }

        #expect(settings.watchedPortsExpression == "3000")
        #expect(viewModel.portExpression == "3000")
        #expect(settings.theme == .system)
        #expect(refreshCount == 0)
        #expect(commitCount == 0)
    }

    @Test func settingsSavePublishesNormalizedExpression() throws {
        let store = InMemorySettingsStore()
        let settings = AppSettings(store: store)
        let viewModel = makeViewModel(settings: settings)
        let preset = AppDefaults.portPresets[0]
        var draft = viewModel.makeSettingsDraft()
        draft.portExpression = "  \(preset.expression)  "

        try viewModel.saveSettingsDraft(draft)

        #expect(settings.watchedPortsExpression == preset.expression)
        #expect(viewModel.portExpression == preset.expression)
        #expect(viewModel.currentProfileTitle == preset.title)
    }

    @MainActor
    @Test func copyActionsShowFeedbackAndClearItAfterDelay() async {
        var copied: [String] = []
        let viewModel = PortMonitorViewModel(
            settings: AppSettings(store: InMemorySettingsStore()),
            onRefresh: {},
            onCopyText: { copied.append($0) },
            copyFeedbackDurationNanoseconds: 20_000_000
        )
        let status = PortStatus(port: 3000, isOpen: true, pid: 42, processName: "node", startTime: fixtureStartTime)
        let dockerRow = DockerContainerPortRow(
            id: "api",
            name: "api",
            detail: "3000 -> 3000",
            copyCandidates: [
                DockerPortCopyCandidate(label: "3000", urlString: "http://localhost:3000")
            ]
        )
        viewModel.statuses = [status]

        viewModel.copyLocalhostURL(for: status)
        viewModel.copyPortDetails(for: status)
        viewModel.copyDockerContainerURL(for: dockerRow)
        viewModel.copyOpenPortsSummary()

        #expect(copied.count == 4)
        #expect(viewModel.copyFeedbackMessage == "복사됨")

        #expect(await eventually { viewModel.copyFeedbackMessage == nil })
    }

}

@MainActor private func makeViewModel(settings: AppSettings) -> PortMonitorViewModel {
    PortMonitorViewModel(
        settings: settings,
        parser: PortRangeParser(),
        onRefresh: {},
        onSettingsRefresh: {},
        onKill: { _ in .invalidated },
        onKillSettled: {},
        onIntervalChange: { _ in },
        onOpenLocalhost: { _ in },
        onCopyText: { _ in }
    )
}

@MainActor private func eventually(
    timeout: TimeInterval = 2,
    _ predicate: @MainActor () -> Bool
) async -> Bool {
    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    repeat {
        if predicate() {
            return true
        }
        try? await Task.sleep(nanoseconds: 1_000_000)
    } while ProcessInfo.processInfo.systemUptime < deadline
    return predicate()
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue: Value

    init(_ value: Value) {
        storedValue = value
    }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return storedValue
    }

    func withValue(_ body: (inout Value) -> Void) {
        lock.lock()
        body(&storedValue)
        lock.unlock()
    }
}

private final class KillWorkerGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var isOpen = false

    func waitUntilOpened() {
        condition.lock()
        while !isOpen {
            condition.wait()
        }
        condition.unlock()
    }

    func open() {
        condition.lock()
        isOpen = true
        condition.broadcast()
        condition.unlock()
    }
}

private struct TestFailure: Error, CustomStringConvertible, Sendable {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

private let fixtureStartTime = ProcessStartTime(seconds: 1, microseconds: 0)
