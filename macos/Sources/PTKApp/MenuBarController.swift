import AppKit
import SwiftUI
import PTKCore

typealias PortScanWorker = @Sendable ([UInt16]) throws -> [PortStatus]
typealias ServiceSnapshotWorker = @Sendable ([DatabaseEndpoint]) throws -> ServiceSnapshot
typealias KillWorker = @Sendable (KillTarget) async throws -> Void

enum KillRequestResult: Sendable {
    case settled(errorMessage: String?)
    case invalidated
}

struct ServiceStatusCompositionPolicy: Equatable, Sendable {
    let builtInDatabasePorts: Set<UInt16>

    init(defaultDatabaseEndpoints: [DatabaseEndpoint] = ServiceMonitor.defaultDatabaseEndpoints) {
        self.builtInDatabasePorts = Set(defaultDatabaseEndpoints.map(\.port))
    }

    func customEndpointsExcludingBuiltInPorts(_ endpoints: [DatabaseEndpoint]) -> [DatabaseEndpoint] {
        endpoints.filter { !builtInDatabasePorts.contains($0.port) }
    }

    func compose(defaultStatuses: [ServiceStatus], customStatuses: [ServiceStatus]) -> [ServiceStatus] {
        defaultStatuses + customStatuses
    }
}
@MainActor
private final class SettingsNotificationEligibility: PortChangeNotificationEligibilityProviding {
    private let settings: AppSettings
    private let parser: PortRangeParser

    init(settings: AppSettings, parser: PortRangeParser) {
        self.settings = settings
        self.parser = parser
    }

    var notificationsEnabled: Bool {
        (try? settings.loadPortChangeNotificationPreference().isEnabled) ?? false
    }

    var selectedNotificationPorts: Set<UInt16> {
        guard let preference = try? settings.loadPortChangeNotificationPreference(),
              let expression = preference.portsExpression,
              let ports = try? parser.parse(expression) else { return [] }
        return Set(ports)
    }

    var notificationEligibilityRevision: UInt64 {
        settings.portChangeNotificationEligibilityRevision
    }
}

@MainActor
private final class SystemNotificationClock: PortChangeNotificationClock {
    var monotonicTime: TimeInterval { ProcessInfo.processInfo.systemUptime }
}

@MainActor
protocol PortChangeNotificationResponseHandling: AnyObject {
    func attachPanelHandler(_ handler: @escaping @MainActor @Sendable () -> Void)
    func detachPanelHandler()
}
extension UserNotificationClient: PortChangeNotificationResponseHandling {}

private enum UnavailableNotificationError: Error {
    case unbundledProcess
}

@MainActor
private final class UnavailableNotificationClient:
    PortChangeNotificationPermissionProviding,
    PortChangeNotificationDelivering
{
    func notificationPermissionStatus() async -> PortChangeNotificationPermissionStatus {
        .unknown
    }

    func requestNotificationPermission() async throws {
        throw UnavailableNotificationError.unbundledProcess
    }

    func deliver(_ candidate: PortChangeNotificationCandidate) async throws {
        throw UnavailableNotificationError.unbundledProcess
    }
}
@MainActor
final class MenuBarController: NSObject {
    private let settings: AppSettings
    private let parser: PortRangeParser
    private let portScanWorker: PortScanWorker
    private let serviceSnapshotWorker: ServiceSnapshotWorker
    private let killWorker: KillWorker
    private var refreshSchedulers: [RefreshScheduler] = []
    private var statusItem: NSStatusItem?
    private var refreshTimer: Timer?
    private(set) lazy var viewModel: PortMonitorViewModel = makeViewModel()
    private var panel: NSPanel?
    private var hostingController: NSHostingController<ContentView>?
    private var statuses: [PortStatus] = []
    private var serviceStatuses: [ServiceStatus] = []
    private var dockerContainerRows: [DockerContainerPortRow] = []
    private var previousStatusesForChanges: [PortStatus]?
    private var recentPortChanges: [PortChange] = []
    private var portErrorMessage: String?
    private var serviceErrorMessage: String?
    private let portRefreshState = RefreshState()
    private let serviceRefreshState = RefreshState()
    private var isStopped = false
    private var killTask: Task<String?, Never>?
    private var activeKillID: UUID?
    private let notificationCoordinator: PortChangeNotificationCoordinator
    private weak var notificationResponseHandler: (any PortChangeNotificationResponseHandling)?
    private var watchedEpoch: UInt64 = 0
    private(set) var lastRefreshTriggerForTesting: RefreshTrigger?
    static let quietRefreshCadence: TimeInterval = 30

    private enum RefreshCadence {
        case normal
        case quiet
    }

    private var refreshCadence: RefreshCadence = .quiet


    private struct KillOperation {
        let id: UUID
        let task: Task<String?, Never>
    }

    var newestRequestedGenerationForTesting: Int? {
        portRefreshState.newestRequestedGeneration
    }

    var activeGenerationsForTesting: [Int] {
        portRefreshState.activeRefreshes.keys.sorted()
    }

    var pendingGenerationForTesting: Int? {
        portRefreshState.pendingRefresh?.generation
    }

    func settlePortForTesting(generation: Int, statuses: [PortStatus]) {
        settlePortRefresh(PortChangeNotificationSnapshot(
            generation: UInt64(generation),
            watchedEpoch: watchedEpoch,
            watchedPorts: Set((try? parser.parse(settings.watchedPortsExpression)) ?? []),
            statuses: statuses
        ))
    }

    func settlePortErrorForTesting(generation: Int, errorMessage: String) {
        failPortRefresh(generation: generation, errorMessage: errorMessage)
    }

    func settleServiceForTesting(generation: Int, snapshot: ServiceSnapshot) {
        settleServiceRefresh(generation: generation, snapshot: snapshot)
    }

    func settleServiceErrorForTesting(generation: Int, errorMessage: String) {
        failServiceRefresh(generation: generation, errorMessage: errorMessage)
    }

    init(
        settings: AppSettings = AppSettings(),
        parser: PortRangeParser = PortRangeParser(),
        scanner: PortScanner = PortScanner(),
        serviceMonitor: ServiceMonitor = ServiceMonitor(),
        killService: KillService = KillService(),
        portScanWorker: PortScanWorker? = nil,
        serviceSnapshotWorker: ServiceSnapshotWorker? = nil,
        killWorker: KillWorker? = nil,
        notificationPermission: (any PortChangeNotificationPermissionProviding)? = nil,
        notificationDelivery: (any PortChangeNotificationDelivering)? = nil,
        notificationResponseHandler: (any PortChangeNotificationResponseHandling)? = nil,
        notificationClock: (any PortChangeNotificationClock)? = nil
    ) {
        self.settings = settings
        self.parser = parser
        self.portScanWorker = portScanWorker ?? { ports in
            scanner.scan(ports: ports)
        }
        self.killWorker = killWorker ?? { target in
            try await killService.terminateAndWaitForPortRelease(target: target)
        }

        let compositionPolicy = ServiceStatusCompositionPolicy()
        self.serviceSnapshotWorker = serviceSnapshotWorker ?? { customEndpoints in
            let defaultSnapshot = serviceMonitor.scanWithDetails()
            let filteredEndpoints = compositionPolicy.customEndpointsExcludingBuiltInPorts(customEndpoints)
            let customStatuses = filteredEndpoints.isEmpty
                ? []
                : ServiceMonitor(databaseEndpoints: filteredEndpoints).databaseStatuses(group: .custom)
            return ServiceSnapshot(
                statuses: compositionPolicy.compose(
                    defaultStatuses: defaultSnapshot.statuses,
                    customStatuses: customStatuses
                ),
                dockerContainerRows: defaultSnapshot.dockerContainerRows
            )
        }
        precondition((notificationPermission == nil) == (notificationDelivery == nil))
        let unavailableNotificationClient = notificationPermission == nil
            ? UnavailableNotificationClient()
            : nil
        let permission = notificationPermission ?? unavailableNotificationClient!
        let delivery = notificationDelivery ?? unavailableNotificationClient!
        let watchedPorts = Set((try? parser.parse(settings.watchedPortsExpression)) ?? [])
        self.notificationCoordinator = PortChangeNotificationCoordinator(
            watchedPorts: watchedPorts,
            permission: permission,
            delivery: delivery,
            clock: notificationClock ?? SystemNotificationClock(),
            eligibility: SettingsNotificationEligibility(settings: settings, parser: parser)
        )
        self.notificationResponseHandler = notificationResponseHandler

        super.init()
        refreshSchedulers = [
            RefreshScheduler(interval: settings.refreshInterval) { [weak self] trigger, completion in
                guard let self else { return completion() }
                self.lastRefreshTriggerForTesting = trigger
                if let request = self.portRefreshState.request(completion: completion) {
                    self.startPortRefresh(request)
                }
                self.updateRefreshProgress()
            },
            RefreshScheduler(interval: settings.refreshInterval) { [weak self] _, completion in
                guard let self else { return completion() }
                if let request = self.serviceRefreshState.request(completion: completion) {
                    self.startServiceRefresh(request)
                }
                self.updateRefreshProgress()
            }
        ]
    }

    var isPanelVisible: Bool {
        panel?.isVisible == true
    }

    var currentRefreshTimerInterval: TimeInterval? {
        refreshTimer?.timeInterval
    }

    var activeRefreshCadenceSeconds: TimeInterval {
        switch refreshCadence {
        case .normal:
            settings.refreshInterval.rawValue
        case .quiet:
            Self.quietRefreshCadence
        }
    }

    func start(showPanelOnLaunch: Bool = false) {
        guard !isStopped else { return }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        item.menu = nil
        item.button?.action = #selector(togglePopover)
        item.button?.target = self
        configureStatusButton()
        notificationCoordinator.start()
        setupPanel()
        notificationResponseHandler?.attachPanelHandler { [weak self] in
            self?.showPanelFromNotification()
        }
        Task { [weak notificationCoordinator] in
            await notificationCoordinator?.refreshPermissionStatus()
        }
        triggerRefresh(.startup)
        scheduleRefreshTimer()

        if showPanelOnLaunch {
            showPanelForAutomation()
        }
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true
        refreshSchedulers.forEach { $0.stop() }
        portRefreshState.stop()
        serviceRefreshState.stop()
        killTask?.cancel()
        killTask = nil
        activeKillID = nil
        viewModel.cancelActiveWork()
        viewModel.isRefreshing = false

        refreshTimer?.invalidate()
        refreshTimer = nil
        (panel as? PTKPanel)?.onOrderOut = nil
        panel?.orderOut(nil)
        panel = nil
        hostingController = nil
        notificationResponseHandler?.detachPanelHandler()
        notificationCoordinator.stop()
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
        }
        statusItem = nil
    }
    func refreshNotificationPermissionStatus() async {
        await viewModel.refreshNotificationPermissionStatus()
    }

    func writePanelSnapshot(to url: URL) throws {
        guard let view = hostingController?.view else {
            throw CocoaError(.fileNoSuchFile)
        }
        try writeSnapshot(of: view, to: url)
    }

    func writeSettingsSnapshot(to url: URL) throws {
        try writePanelSnapshot(to: url)
    }

    func writeButtonInteractionSnapshot(to url: URL) throws {
        let hosting = NSHostingController(
            rootView: PTKButtonInteractionPreview()
                .preferredColorScheme(viewModel.theme.preferredColorScheme)
        )
        let fittingSize = hosting.sizeThatFits(in: NSSize(width: 260, height: 120))
        hosting.view.frame = NSRect(
            origin: .zero,
            size: NSSize(width: max(fittingSize.width, 200), height: max(fittingSize.height, 90))
        )
        try writeSnapshot(of: hosting.view, to: url)
    }

    private func writeSnapshot(of view: NSView, to url: URL) throws {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw CocoaError(.fileWriteUnknown)
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }

    private func makeViewModel() -> PortMonitorViewModel {
        PortMonitorViewModel(
            settings: settings,
            parser: parser,
            onRefresh: { [weak self] in
                self?.triggerRefresh(.manual)
            },
            onSettingsRefresh: { [weak self] in
                self?.triggerRefresh(.settings)
            },
            onKill: { [weak self] target in
                guard let operation = self?.beginKill(target) else { return .invalidated }
                let errorMessage = await operation.task.value
                guard let self else { return .invalidated }
                return self.finishKill(operationID: operation.id, errorMessage: errorMessage)
            },
            onKillSettled: { [weak self] in
                self?.triggerRefresh(.kill)
            },
            onIntervalChange: { [weak self] interval in
                self?.refreshSchedulers.forEach { $0.changeInterval(to: interval) }
                self?.applyCurrentPanelCadence()
            },
            onOpenLocalhost: { url in
                NSWorkspace.shared.open(url)
            },
            onCopyText: { text in
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(text, forType: .string)
            },
            onWatchedPortsCommitted: { [weak self] oldPorts, newPorts in
                guard oldPorts != newPorts else { return }
                self?.notificationCoordinator.commitWatchedPorts(newPorts)
                self?.watchedEpoch &+= 1
            },
            onPermissionRefreshUpdate: { [weak self] in
                guard let self else {
                    return NotificationPermissionUpdate(status: .unknown, errorMessage: nil)
                }
                await self.notificationCoordinator.refreshPermissionStatus()
                return NotificationPermissionUpdate(
                    status: self.notificationCoordinator.permissionStatus,
                    errorMessage: self.notificationCoordinator.lastPermissionRequestError.map(String.init(describing:))
                )
            },
            onPermissionRequestUpdate: { [weak self] in
                guard let self else {
                    return NotificationPermissionUpdate(status: .unknown, errorMessage: nil)
                }
                await self.notificationCoordinator.requestPermissionIfNeeded()
                return NotificationPermissionUpdate(
                    status: self.notificationCoordinator.permissionStatus,
                    errorMessage: self.notificationCoordinator.lastPermissionRequestError.map(String.init(describing:))
                )
            },
            onOpenNotificationSettings: { url in
                NSWorkspace.shared.open(url)
            }
        )
    }

    private func setupPanel() {
        let contentView = ContentView(viewModel: viewModel)
        let hosting = NSHostingController(rootView: contentView)
        hosting.view.frame = NSRect(origin: .zero, size: ContentView.panelSize)
        hostingController = hosting

        let utilityPanel = PTKPanel(
            contentRect: NSRect(origin: .zero, size: ContentView.panelSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        utilityPanel.contentViewController = hosting
        utilityPanel.backgroundColor = .clear
        utilityPanel.isOpaque = false
        utilityPanel.hasShadow = true
        utilityPanel.sharingType = .readOnly
        utilityPanel.hidesOnDeactivate = true
        utilityPanel.isReleasedWhenClosed = false
        utilityPanel.level = .floating
        utilityPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        utilityPanel.onOrderOut = { [weak self] in
            self?.applyQuietCadence()
        }
        panel = utilityPanel
    }

    private func configureStatusButton() {
        guard let button = statusItem?.button else { return }
        let content = viewModel.menuBarStatusContent
        button.title = content.countText
        button.image = NSImage(
            systemSymbolName: content.symbolName,
            accessibilityDescription: content.accessibilityLabel
        )
        button.image?.isTemplate = true
        button.image?.setName(NSImage.Name(content.symbolName))
        button.imagePosition = .imageLeading
        button.toolTip = content.toolTip
        button.setAccessibilityLabel(content.accessibilityLabel)
    }

    @objc func togglePopover(_ sender: Any?) {
        guard let button = statusItem?.button else { return }

        if panel?.isVisible == true {
            panel?.orderOut(sender)
        } else {
            showPanel(relativeTo: button)
        }
    }

    private func showPanel(relativeTo button: NSStatusBarButton) {
        guard let window = button.window, let panel else { return }
        let buttonFrameInWindow = button.convert(button.bounds, to: nil)
        let buttonFrame = window.convertToScreen(buttonFrameInWindow)
        let visibleFrame = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        let panelSize = ContentView.panelSize

        let centeredX = buttonFrame.midX - panelSize.width / 2
        let x = min(max(centeredX, visibleFrame.minX + 8), visibleFrame.maxX - panelSize.width - 8)
        let y = buttonFrame.minY - panelSize.height - 8
        panel.setFrameOrigin(NSPoint(x: x, y: max(y, visibleFrame.minY + 8)))
        panel.makeKeyAndOrderFront(nil)
        applyNormalCadence(triggerRefresh: true)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func showPanelForAutomation() {
        guard let panel else { return }
        let visibleFrame = NSScreen.main?.visibleFrame ?? .zero
        let panelSize = ContentView.panelSize
        let x = visibleFrame.midX - panelSize.width / 2
        let y = visibleFrame.midY - panelSize.height / 2
        panel.setFrameOrigin(NSPoint(x: x, y: y))
        panel.makeKeyAndOrderFront(nil)
        applyNormalCadence(triggerRefresh: true)
        NSApp.activate(ignoringOtherApps: true)
    }
    func showPanelFromNotification() {
        guard !isStopped else { return }
        guard let panel else { return }
        if panel.isVisible {
            panel.makeKeyAndOrderFront(nil)
        } else if let button = statusItem?.button, button.window != nil {
            showPanel(relativeTo: button)
            return
        } else {
            let visibleFrame = NSScreen.main?.visibleFrame ?? .zero
            let size = ContentView.panelSize
            let x = min(max(visibleFrame.midX - size.width / 2, visibleFrame.minX + 8), visibleFrame.maxX - size.width - 8)
            let y = min(max(visibleFrame.midY - size.height / 2, visibleFrame.minY + 8), visibleFrame.maxY - size.height - 8)
            panel.setFrameOrigin(NSPoint(x: x, y: y))
            panel.makeKeyAndOrderFront(nil)
        }
        applyNormalCadence(triggerRefresh: true)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func scheduleRefreshTimer() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(
            timeInterval: activeRefreshCadenceSeconds,
            target: self,
            selector: #selector(timerFired(_:)),
            userInfo: nil,
            repeats: true
        )
    }

    private func applyCurrentPanelCadence() {
        if isPanelVisible {
            applyNormalCadence(triggerRefresh: false)
        } else {
            applyQuietCadence()
        }
    }

    private func applyNormalCadence(triggerRefresh: Bool) {
        refreshCadence = .normal
        scheduleRefreshTimer()
        if triggerRefresh {
            self.triggerRefresh(.manual)
        }
    }

    private func applyQuietCadence() {
        refreshCadence = .quiet
        scheduleRefreshTimer()
    }

    @objc private func timerFired(_ timer: Timer) {
        triggerRefresh(.timer)
    }

    func performRefresh() {
        triggerRefresh(.manual)
    }

    private func triggerRefresh(_ trigger: RefreshTrigger) {
        for scheduler in refreshSchedulers {
            switch trigger {
            case .startup: scheduler.triggerStartupRefresh()
            case .timer: scheduler.triggerTimerRefresh()
            case .manual: scheduler.triggerManualRefresh()
            case .settings: scheduler.triggerSettingsRefresh()
            case .kill: scheduler.triggerKillRefresh()
            }
        }
    }

    private func startPortRefresh(_ request: RefreshState.Request) {
        let generation = request.generation
        let ports: [UInt16]
        do {
            ports = try parser.parse(settings.watchedPortsExpression)
        } catch {
            failPortRefresh(generation: generation, errorMessage: "포트 설정 오류: \(error)")
            return
        }

        let watchedEpoch = watchedEpoch
        let portScanWorker = portScanWorker
        let task = Task.detached(priority: .utility) { [weak self] in
            guard self != nil, !Task.isCancelled else { return }
            do {
                let statuses = try portScanWorker(ports)
                await self?.settlePortRefresh(PortChangeNotificationSnapshot(
                    generation: UInt64(generation),
                    watchedEpoch: watchedEpoch,
                    watchedPorts: Set(ports),
                    statuses: statuses
                ))
            } catch {
                await self?.failPortRefresh(generation: generation, errorMessage: "\(error)")
            }
        }
        portRefreshState.attachTask(task, to: request)
    }

    private func startServiceRefresh(_ request: RefreshState.Request) {
        let generation = request.generation
        let customEndpoints = settings.customServiceEndpoints
        let serviceSnapshotWorker = serviceSnapshotWorker
        let task = Task.detached(priority: .utility) { [weak self] in
            guard self != nil, !Task.isCancelled else { return }
            do {
                let snapshot = try serviceSnapshotWorker(customEndpoints)
                await self?.settleServiceRefresh(generation: generation, snapshot: snapshot)
            } catch {
                await self?.failServiceRefresh(generation: generation, errorMessage: "\(error)")
            }
        }
        serviceRefreshState.attachTask(task, to: request)
    }

    private func settlePortRefresh(_ snapshot: PortChangeNotificationSnapshot) {
        let generation = Int(snapshot.generation)
        guard portRefreshState.activeRefreshes[generation] != nil else { return }
        if portRefreshState.newestRequestedGeneration == generation {
            trackPortChanges(snapshot.statuses)
            statuses = snapshot.statuses
            portErrorMessage = snapshot.statuses.compactMap(\.message).first
            updateViewModel()
            if snapshot.watchedEpoch == watchedEpoch {
                notificationCoordinator.accept(snapshot)
            }
        }
        finishPortRefresh(generation: generation)
    }

    private func failPortRefresh(generation: Int, errorMessage: String) {
        guard portRefreshState.activeRefreshes[generation] != nil else { return }
        if portRefreshState.newestRequestedGeneration == generation {
            portErrorMessage = errorMessage
            updateViewModel()
        }
        finishPortRefresh(generation: generation)
    }

    private func settleServiceRefresh(generation: Int, snapshot: ServiceSnapshot) {
        guard serviceRefreshState.activeRefreshes[generation] != nil else { return }
        if serviceRefreshState.newestRequestedGeneration == generation {
            serviceStatuses = snapshot.statuses
            dockerContainerRows = snapshot.dockerContainerRows
            serviceErrorMessage = nil
            updateViewModel()
        }
        finishServiceRefresh(generation: generation)
    }

    private func failServiceRefresh(generation: Int, errorMessage: String) {
        guard serviceRefreshState.activeRefreshes[generation] != nil else { return }
        if serviceRefreshState.newestRequestedGeneration == generation {
            serviceErrorMessage = errorMessage
            updateViewModel()
        }
        finishServiceRefresh(generation: generation)
    }

    private func finishPortRefresh(generation: Int) {
        if let request = portRefreshState.finish(generation: generation) {
            startPortRefresh(request)
        }
        updateRefreshProgress()
    }

    private func finishServiceRefresh(generation: Int) {
        if let request = serviceRefreshState.finish(generation: generation) {
            startServiceRefresh(request)
        }
        updateRefreshProgress()
    }

    private func updateRefreshProgress() {
        viewModel.isRefreshing = portRefreshState.isRefreshing || serviceRefreshState.isRefreshing
    }

    private func beginKill(_ target: KillTarget) -> KillOperation? {
        guard !isStopped, activeKillID == nil else { return nil }

        let killID = UUID()
        activeKillID = killID
        let killWorker = killWorker
        let task = Task<String?, Never>.detached(priority: .userInitiated) { [killWorker, target] in
            guard !Task.isCancelled else { return nil }
            do {
                try await killWorker(target)
                return nil
            } catch {
                return "\(error)"
            }
        }
        killTask = task
        return KillOperation(id: killID, task: task)
    }

    private func finishKill(operationID: UUID, errorMessage: String?) -> KillRequestResult {
        guard !isStopped, activeKillID == operationID else { return .invalidated }

        activeKillID = nil
        killTask = nil
        return .settled(errorMessage: errorMessage)
    }

    private func trackPortChanges(_ scannedStatuses: [PortStatus]) {
        if let previousStatusesForChanges {
            let occurredAt = Date()
            let changes = PortChange.detect(
                previous: previousStatusesForChanges,
                current: scannedStatuses,
                occurredAt: occurredAt
            )
            if !changes.isEmpty {
                recentPortChanges = Array((changes + recentPortChanges).prefix(4))
            }
        }
        previousStatusesForChanges = PortChange.mergedBaseline(
            previous: previousStatusesForChanges,
            current: scannedStatuses
        )
    }

    private func updateViewModel() {
        viewModel.statuses = statuses
        viewModel.serviceStatuses = serviceStatuses
        viewModel.dockerContainerRows = dockerContainerRows
        viewModel.recentPortChanges = recentPortChanges
        viewModel.errorMessage = [portErrorMessage, serviceErrorMessage]
            .compactMap { $0 }
            .joined(separator: "\n")
            .nilIfEmpty
        configureStatusButton()
    }
}

private final class PTKPanel: NSPanel {
    var onOrderOut: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func orderOut(_ sender: Any?) {
        super.orderOut(sender)
        onOrderOut?()
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
