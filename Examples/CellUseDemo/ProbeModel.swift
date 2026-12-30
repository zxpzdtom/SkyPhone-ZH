// SkyPhone 中文版：修改界面文字与本机提示。
import CellUseTunnel
import DeviceHubClient
import DeviceHubCore
import DeviceHubDiagnostics
import DeviceHubLive
import DeviceHubMedia
import DeviceHubPersistence
import DeviceHubTransport
import Foundation
import NetworkExtension
import Network
import Observation
import PhoneProbeCore
import CellUse
import UIKit
import UserNotifications
import Vision

// A waiting Bonjour browser reports a policy denial explicitly. Silence
// or an empty browse is not evidence of a permission decision.
@MainActor final class PhoneNetworkProbe {
    private let browser = NWBrowser(for: .bonjour(type: "_remotepairing._tcp", domain: nil), using: .tcp)
    private(set) var denied = false
    init() {
        browser.stateUpdateHandler = { [weak self] state in
            switch state {
            case .waiting(.dns(-65570)), .failed(.dns(-65570)):
                Task { @MainActor in self?.denied = true }
            default: break
            }
        }
        browser.start(queue: .main)
    }
    func stop() { browser.cancel() }
}

// Opt in at launch for physical QA. Keep only a bounded in-app cache of
// lifecycle flags, independent of analytics, with file writes off the UI thread.
enum HomeRouteTrace {
    static let enabled = ProcessInfo.processInfo.arguments.contains("-traceHomeRoute")
    private static let writer = DispatchQueue(label:"SkyPhone.HomeRouteTrace")

    static func record(_ event: @autoclosure () -> String) {
        guard enabled else { return }
        let line = "\(ProcessInfo.processInfo.systemUptime) \(event())\n"
        writer.async {
            let url = URL.cachesDirectory.appending(path:"home-route.log")
            var data = (try? Data(contentsOf:url)) ?? Data()
            data.append(contentsOf:line.utf8)
            try? data.suffix(65536).write(to:url,options:.atomic)
        }
    }
}

@MainActor @Observable
final class ProbeModel {
    @ObservationIgnored let localConnection = CellUseTunnelController(
        providerBundleIdentifier: (Bundle.main.bundleIdentifier ?? "com.example.skydive") + ".tunnel")
    private(set) var possibleVPNConflict = false
    private(set) var checkingVPN = false
    private(set) var chatGPTUnreachable = false
    @ObservationIgnored private var connectivityCheck: Task<Void,Never>?
    @ObservationIgnored private var vpnBaseline: ChatGPTReachability.Result = .unknown

    func connectLocalVPN(confirmSwitch: @MainActor () async -> Bool,
                         onConflict: (@MainActor (ProbeModel) async -> Bool)? = nil) async throws {
        let generation = localConnection.manualStartGeneration
        if localConnection.status != .connected { clearVPNWarning() }
        // Baseline is best-effort. Never wait for it or mistake a late response
        // on the new route for evidence that the old one worked.
        let baseline = Task { @MainActor in
            guard localConnection.status != .connected else { return }
            let result = await ChatGPTReachability.check()
            guard !Task.isCancelled, generation == localConnection.manualStartGeneration,
                  localConnection.status != .connected else { return }
            vpnBaseline = result
        }
        defer { baseline.cancel() }
        #if SKY_EXTERNAL
        try await localConnection.connectExternalOnly()
        #else
        try await localConnection.connect(displayName:"SkyPhone 中文版", confirmSwitch:confirmSwitch)
        #endif
        try Task.checkCancellation()
        guard generation != localConnection.manualStartGeneration else {
            if localConnection.usingExistingRoute { clearVPNWarning() }
            return
        }
        checkVPNReachability(recheck: false)
        // Only a new manual start with a known-good baseline can have displaced
        // working access. Reusing a route (including Try anyway) never prompts.
        guard let onConflict, vpnBaseline == .reachable else { return }
        let started = localConnection.manualStartGeneration
        await connectivityCheck?.value
        try Task.checkCancellation()
        guard ownsVPN(started) else { throw CancellationError() }
        if possibleVPNConflict {
            guard await onConflict(self), !Task.isCancelled, ownsVPN(started) else {
                throw CancellationError()
            }
        }
    }

    func ownsVPN(_ generation: UInt64) -> Bool {
        generation == localConnection.manualStartGeneration &&
            localConnection.status == .connected && !localConnection.usingExistingRoute
    }

    func checkVPNReachability(recheck: Bool = true) {
        guard localConnection.status == .connected, !localConnection.usingExistingRoute else {
            clearVPNWarning()
            return
        }
        connectivityCheck?.cancel()
        let generation = localConnection.manualStartGeneration
        let before = vpnBaseline
        checkingVPN = true
        connectivityCheck = Task { [weak self] in
            let after = await ChatGPTReachability.afterSwitch()
            guard let self, !Task.isCancelled else { return }
            checkingVPN = false
            guard ownsVPN(generation) else {
                clearVPNWarning()
                return
            }
            // An inconclusive retry cannot establish that access was restored.
            if after != .unknown || !possibleVPNConflict {
                chatGPTUnreachable = after == .unreachable
                possibleVPNConflict = ChatGPTReachability.possibleConflict(before:before, after:after)
            }
            SkyPhoneAnalytics.vpnReachability(before:before, after:after, recheck:recheck)
        }
    }

    var vpnRecoveryHint: String {
        possibleVPNConflict
            ? "连接 SkyPhone 后，ChatGPT 停止响应。请换个网络，或断开 SkyPhone 的 VPN 并重连原来的 VPN。"
            : "无法连接 ChatGPT，请检查网络。若需要其他 VPN，请断开 SkyPhone 的 VPN，再重连常用 VPN。"
    }

    func clearVPNWarning() {
        connectivityCheck?.cancel()
        vpnBaseline = .unknown
        checkingVPN = false
        chatGPTUnreachable = false
        possibleVPNConflict = false
    }

    // Match the exact Settings row without exposing the phone name, a device
    // identifier, or any part of the secret. This label is not authentication.
    private(set) var pairingHostName = PairingHostLabel.base
    private(set) var advertising = false
    private(set) var pairedNow = false
    private(set) var justPairedDevice: DeviceSummary?
    var phoneReady: Bool {
        guard canArmControlDemo, let frame = latestFrame else { return false }
        return frame.glideGeometry != nil
    }
    private(set) var evidence = ProbeEvidence()
    private(set) var devices: [DeviceSummary] = []
    private(set) var message = "正在准备本机运行环境…"
    private(set) var pairingAttempt: PairingAttempt?
    private(set) var needsPairingSaveRecovery = false
    private(set) var pairingSummary: String?
    private(set) var challenge = ProbeChecks.newChallenge()
    private(set) var pairing = false
    private(set) var connecting = false
    private(set) var closing = false
    private(set) var testing = false
    private(set) var inputReady = false
    private(set) var inputRevision: UInt64 = 0
    private(set) var initialized = false
    private(set) var backgrounded = false
    @ObservationIgnored private(set) var previousFrameTime = Date.distantPast
    @ObservationIgnored var liveFrameSignal: AsyncStream<Void>.Continuation?
    private(set) var latestFrame: RemoteDisplayFrame?
    private(set) var receivedFrameCount = 0
    private(set) var lastSelfTapBlocker: String?
    private(set) var targetVisibleAtLastAttempt: Bool?
    private(set) var targetGeometryStatus: ProbeTargetGeometry.Status?
    private(set) var lastFailure: DeviceHubError?
    private(set) var startupFailurePhase: SetupJourney.StartupPhase?
    private(set) var discoveryActive = false
    private(set) var discoveryMessage = "尚未开始查找设备。"
    private(set) var discoveryStarts = 0
    private(set) var discoverySnapshots = 0
    private(set) var discoveryEndReason: AvailabilityObserver<[DeviceSummary]>.EndReason?
    private(set) var transportEvents: [TransportEvent] = []
    private(set) var mediaFailures: [MediaFailureProbe.Event] = []
    private(set) var decoderConfigurations: [MediaFailureProbe.DecoderConfiguration] = []
    private(set) var backgroundSample: RemoteDisplayFrame?
    private(set) var backgroundFrameTimings: [Double] = []
    private(set) var backgroundSampleDelay: Double?
    private(set) var lifecycleEvents: [LifecycleEvent] = []
    let continuedWork = ContinuedWork.shared
    private(set) var extendedRun = false
    private(set) var calculator = CalculatorEvidence()
    struct CalculatorEvidence: Encodable {
        var status = "notArmed"
        var matchingZeroFrames = 0
        var commandSubmitted = false
        var resultVerified = false
        var commandDelay: Double?
        var verificationDelay: Double?
        var recognition: CalculatorOCR.Diagnostics?
        var recognitionDurationSeconds: Double?
        var staleRecognitionFrames = 0
        var recognitionErrorStage: String?
        var recognitionErrorCode: Int?
    }
    private(set) var selectedTap = SelectedTapEvidence()
    private(set) var selectedReference: RemoteDisplayFrame?
    private(set) var selectedPoint: CGPoint?
    private(set) var selectedResult: RemoteDisplayFrame?
    @ObservationIgnored private var selectedSignature: ScreenMatch.Signature?
    @ObservationIgnored private var selectedGate = SelectedTapGate()
    @ObservationIgnored private var selectedAcceptedAt: Date?
    @ObservationIgnored private var selectedBackgroundEntry: Double?
    struct SelectedTapEvidence: Encodable {
        var status = "captureCalculatorFirst"
        var targetSelected = false
        var armed = false
        var matchingFrames = 0
        var comparison: ScreenMatch.Comparison?
        var commandAttempted = false
        var commandAccepted = false
        var minimumBackgroundSeconds: Double?
        var commandBackgroundSeconds: Double?
        var afterImageBackgroundSeconds: Double?
        var afterImageReceived = false
        var afterImageChanged = false
        var userConfirmedZeroToSeven = false
        let verificationMethod = "userSelectedTargetAndVisualComparison"
    }
    struct SequenceActionEvidence: Encodable {
        let step: Int
        var freshFramesBeforeCommand = 0
        var commandAttempted = false
        var commandAccepted = false
        var commandBackgroundSeconds: Double?
        var acceptedBackgroundSeconds: Double?
        var afterImageBackgroundSeconds: Double?
    }
    struct SequenceEvidence: Encodable {
        var status = "notArmed"
        var consecutiveFreshFrames = 0
        var intermediateImageReceived = false
        var finalImageReceived = false
        var userConfirmedZeroSevenSeventySeven = false
        var stopReason: String?
        var actions = [SequenceActionEvidence(step: 1), SequenceActionEvidence(step: 2)]
        let minimumBackgroundSeconds = 3
        let mode = "transportOnly"
        let verificationMethod = "orderedAcknowledgedTapsWithFreshFramesAndUserConfirmed77"
    }
    private(set) var sequence = SequenceEvidence()
    private(set) var sequenceIntermediate: RemoteDisplayFrame?
    private(set) var sequenceResult: RemoteDisplayFrame?
    @ObservationIgnored private var sequenceGate = SelectedSequenceGate(mode: .transportOnly)
    @ObservationIgnored private var sequenceAcceptedAt: Date?
    @ObservationIgnored private var sequenceBackgroundEntry: Double?

    private(set) var agentRun: OnDeviceAgentRun?
    var canArmAgentDemo: Bool { agentRun == nil && canArmSelectedTap }
    var agentHint: String {
        if let agentRun {
            if agentRun.demo != "calculator" {
                return agentRun.active ? (agentRun.demo == "swipe" ? "准备就绪。请竖屏打开系统设置首页，20 秒内不要触摸屏幕。" : "准备就绪。请在备忘录中新建草稿，将光标置于正文并使用美式英文键盘，20 秒内不要触摸屏幕。") : "请在下方检查控制结果。测试其他项目时请重新连接。"
            }
            return agentRun.active ? (extendedRun ? "准备就绪。现在打开已清零的计算器，110 秒内不要触摸屏幕。首次判断会等待 60 秒。" : "准备就绪。打开已清零的计算器，25 秒内不要触摸屏幕。") : "请在下方检查结果。再次运行前请重新连接。"
        }
        if selectedPoint == nil { return "先截取显示 0 的计算器画面，再选择数字 7。" }
        if extendedRun && (!continuedWork.running || ProcessInfo.processInfo.systemUptime - runStartedAt > 25) {
            return "重新开始延长测试，并在 25 秒内启动。"
        }
        if !hasSession || evidence.ended { return "目标已保存。请重新连接，再启动演示。" }
        if !inputReady { return "等待输入就绪。" }
        return "演示已准备好，将依次点击、等待、再次点击并结束。启动后请打开已清零的计算器。"
    }
    func armAgentDemo() {
        guard canArmAgentDemo, let session, let point = selectedPoint else { message = agentHint; return }
        if extendedRun && !continuedWork.requireAgentRun() { message = "延长测试已结束，请重新开始。"; return }
        let agent = ScriptedPhoneAgent(actions: [.tap(x: point.x, y: point.y), .wait(seconds: 1),
                                                .tap(x: point.x, y: point.y), .finish])
        armRuntime(session: session, agent: agent, provider: "ScriptedPhoneAgent.tapWaitTapFinish", demo: "calculator")
    }
    var canArmControlDemo: Bool {
        !closing && !extendedRun && agentRun == nil && hasSession && inputReady && !backgrounded && !evidence.ended &&
        !selectedGate.attempted && !selectedGate.armed && sequenceGate.stage == .idle
    }
    var glideStatus = ""
    func armGlide(goal: String, key: String?) {
        guard canArmControlDemo, let session else { return }
        let agent: any PhoneAgent
        if let key {
            agent = GlideAgent(key: key, goal: goal) { [weak self] message in
                await self?.setGlideStatus(message)
            }
        } else if let name = LabelAgent.label(goal) {
            agent = LabelAgent(target: name)
        } else if let action = GlideCommand.local(goal) {
            agent = ScriptedPhoneAgent(actions: [action, .finish])
        } else { return }
        armRuntime(session: session, agent: agent, provider: key == nil ? "本机" : "OpenAI", demo: "Glide")
        message = "现在切换到目标应用。返回 SkyPhone 即可取消。"
        glideStatus = ""
    }
    private func setGlideStatus(_ text: String) { glideStatus = text }
    func armControlDemo(_ demo: String) {
        guard canArmControlDemo, let session, ["swipe", "text"].contains(demo) else { return }
        let action: PhoneAction = demo == "swipe"
            ? .swipe(fromX: 0.5, fromY: 0.75, toX: 0.5, toY: 0.3, duration: 0.6)
            : .typeText("Phone harness test 20")
        armRuntime(session: session, agent: ScriptedPhoneAgent(actions: [action, .finish]),
                   provider: "ScriptedPhoneAgent." + demo, demo: demo)
    }
    private func armRuntime(session: DeviceSession, agent: any PhoneAgent, provider: String, demo: String) {
        let generation = evidence.generation
        agentRun = OnDeviceAgentRun(runID: generation, session: session, agent: agent, providerName: provider, extended: extendedRun, demo: demo) { [weak self] in
            Task { @MainActor in
                guard let self, self.evidence.generation == generation else { return }
                if self.extendedRun, self.continuedWork.running, let result = self.agentRun?.report.runner {
                    let completed = result.status == .completed
                    self.continuedWork.updateAgentProgress(resolvedDecisions: result.observations.filter { $0.resolvedSeconds != nil }.count, completed: completed)
                    if completed && !self.continuedWork.agentWorkComplete {
                        self.message = "操作已完成，正在保存剩余的测试记录。"
                        return
                    }
                    self.continuedWork.finish(success: completed)
                }
                await self.closeSession(generation: generation)
                self.message = "测试已结束，请检查结果并查看报告。"
            }
        }
        message = agentHint
    }

    var canArmSequence: Bool { !extendedRun && canArmSelectedTap }
    var sequenceHint: String {
        if selectedPoint == nil { return "请截取已清零的计算器画面，再在图中选中数字 7 的中心。" }
        if sequenceGate.active { return "准备就绪。现在打开已清零的计算器，15 秒内不要触摸屏幕。" }
        if sequenceGate.stage == .complete { return "请检查两张结果图并确认是否依次看到 0、7、77。" }
        if sequenceGate.stage == .stopped { return "序列已停止：\(sequenceGate.stopReason ?? "unknown")。重新连接后重试。" }
        if extendedRun { return "快速测试需要普通连接。请停止，重新查找并连接。" }
        if !hasSession || evidence.ended { return "目标已保存。请使用普通连接，再启动两次点击。" }
        if !inputReady { return "等待输入就绪。" }
        return "启动两次点击后，打开已清零的计算器并等待 15 秒。两次点击之间将截屏，下一步不会以截图内容为条件。"
    }

    var selectedTapHint: String {
        if sequenceGate.active || sequenceGate.attemptedActions > 0 { return "本轮输入由两步测试控制。请在下方核对结果。" }
        if selectedSignature == nil { return "截取已清零的计算器画面，在下方图片中选择 7。" }
        if selectedGate.attempted { return "本轮已尝试一次点击。请核对之后的画面或重新开始。" }
        if selectedGate.armed { return extendedRun ? "准备就绪。打开已清零的计算器，90 秒内请勿触摸。" : "准备就绪。打开已清零的计算器并等待 15 秒。" }
        if !hasSession || evidence.ended { return "目标已保存。启动延长测试进行 60 秒验证。" }
        if extendedRun && ProcessInfo.processInfo.systemUptime - runStartedAt > 25 {
            return "已超过本轮两分钟的启动时限。请停止、重新查找，再开启延长测试。"
        }
        if !inputReady { return "等待输入通道就绪。" }
        return extendedRun ? "启动后打开已清零的计算器并等待 90 秒。点击前需连续在后台停留至少 60 秒。" : "目标已保存。选择上方延长测试可验证延迟点击，也可直接启动短测试。"
    }
    var canArmSelectedTap: Bool {
        agentRun == nil && hasSession && inputReady && !evidence.ended && !backgrounded && selectedSignature != nil && !selectedGate.attempted && !selectedGate.armed && sequenceGate.stage == .idle &&
        (!extendedRun || (continuedWork.running && ProcessInfo.processInfo.systemUptime - runStartedAt <= 25))
    }

    var routeMode: ConnectionRoute.Mode = .skyPhone
    var vpnPeer = "10.7.0.1"
    private(set) var routeSnapshot = RouteDiagnostics.Snapshot(mode: .skyPhone)
    private(set) var routeMessage = "请开启 LocalDevVPN，并保持 Wi-Fi 开启以便查找设备。"
    private(set) var applyingRoute = false

    struct TransportEvent: Encodable {
        let sequence: UInt64
        let timestamp: Date
        let stage: DiagnosticStage
        let kind: DiagnosticEventKind
        let failureCode: DiagnosticFailureCode?
    }

    struct LifecycleEvent: Encodable {
        enum Kind: String, Encodable {
            case enteredBackground, enteredForeground, backgroundLeaseStarted
            case firstBackgroundFrame, sessionFailed, sessionEnded, backgroundLeaseExpired
        }
        let kind: Kind
        let elapsedSeconds: Double
        let backgrounded: Bool
        let receivedFrames: Int
        let backgroundSecondsRemaining: Double?
    }

    @ObservationIgnored private var client: DeviceHubClient?
    @ObservationIgnored private var diagnosticsRecorder: DiagnosticRecorder?
    @ObservationIgnored private var routeDiagnostics: RouteDiagnostics?
    @ObservationIgnored private let availability = AvailabilityObserver<[DeviceSummary]>()
    @ObservationIgnored private var discoveryStoppedByUser = false
    @ObservationIgnored private(set) var session: DeviceSession?
    @ObservationIgnored private var nativeGeneration: SessionGeneration?
    @ObservationIgnored private var runStartedAt = ProcessInfo.processInfo.systemUptime
    @ObservationIgnored private var backgroundStartedAt: Double?
    @ObservationIgnored private var pairingTask: Task<Void, Never>?
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var framesTask: Task<Void, Never>?
    @ObservationIgnored private var probeTask: Task<Void, Never>?
    @ObservationIgnored private var backgroundLease: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var pendingTap: TapVerification?
    private(set) var selfTapPassed = false
    @ObservationIgnored private var calculatorSentAt: Date?
    @ObservationIgnored private var calculatorZeroLayout: CalculatorScreen?
    @ObservationIgnored private var calculatorArmed = false

    var hasSession: Bool { session != nil }
    var canStart: Bool { initialized && !pairing && !connecting && !closing && !hasSession && !applyingRoute && !continuedWork.pending }

    var canStartExtended: Bool {
        canStart || (initialized && hasSession && !extendedRun && !pairing && !connecting && !closing && !testing && !applyingRoute && !continuedWork.pending && selectedSignature != nil)
    }

    func startExtended(to device: DeviceSummary) {
        guard canStartExtended, !backgrounded else { return }
        if hasSession {
            let generation = evidence.generation
            closing = true
            Task {
                await closeSession(generation: generation)
                guard evidence.generation == generation, !discoveryStoppedByUser, !backgrounded else { return }
                startExtended(to: device)
            }
            return
        }
        continuedWork.submit(start: { [weak self] in
            guard let self, !self.backgrounded else {
                ContinuedWork.shared.finish(success: false)
                return
            }
            self.connect(to: device, extended: true)
        }, expire: { [weak self] in
            guard let self else { return }
            self.calculatorArmed = false
            self.calculator.status = "backgroundWorkExpired"
            self.agentRun?.cancel("backgroundWorkExpired", notify: false)
            Task { await self.stop() }
        })
    }

    func prepare() async {
        guard !initialized else { return }
        routeMode = .skyPhone
        vpnPeer = TunnelConfiguration.standard.deviceAddress
        await configureClient()
    }

    @ObservationIgnored private var freshClient: ((UUID?, String) throws -> DeviceHubClient)?
    @ObservationIgnored private var replacingDiscovery = false

    func restartPhoneDiscovery(hostName: String? = nil) async throws {
        guard canStart, !backgrounded, let freshClient else { return }
        // A scene transition can restart the old browser while we await the
        // new diagnostics ID. Keep the browser and client on the same ID.
        guard !replacingDiscovery else { throw GlideReconnectError.busy }
        replacingDiscovery = true
        var resumeDiscovery = false
        defer {
            replacingDiscovery = false
            if resumeDiscovery { startDiscovery() }
        }
        let observer = routeDiagnostics
        await availability.stop()
        try Task.checkCancellation()
        guard canStart, !backgrounded, !discoveryStoppedByUser, observer === routeDiagnostics else { return }
        // DeviceHub schedules Bonjour teardown asynchronously. A fresh browser
        // isolates this attempt from late cleanup while reusing the same vault.
        guard let observer else { return }
        let discoveryID = await observer.replaceDiscovery()
        // Keep the idle client in sync even if Stop arrived during the actor hop.
        guard observer === routeDiagnostics else { return }
        let name = hostName ?? pairingHostName
        client = try freshClient(discoveryID, name)
        pairingHostName = name
        try Task.checkCancellation()
        guard canStart, !backgrounded, !discoveryStoppedByUser else { return }
        resumeDiscovery = true
    }

    func verification(for id: String) async -> (Int, String)? {
        await routeDiagnostics?.verification(for: id)
    }

    func phoneNetworkProbe() -> PhoneNetworkProbe { PhoneNetworkProbe() }

    private func configureClient() async {
        do {
            let route = try ConnectionRoute(mode: routeMode, peer: vpnPeer)
            let directory = try FileManager.default.url(for: .applicationSupportDirectory,
                in: .userDomainMask, appropriateFor: nil, create: true)
            let diagnostics = try DeviceHubDiagnosticsRuntime.live(applicationSupportDirectory: directory)
            diagnosticsRecorder = diagnostics.recorder
            let routeRecorder = RouteDiagnostics(mode: route.mode)
            routeDiagnostics = routeRecorder
            // Use only the screenshot service. Starting the display stream
            // coincided with loss of microphone input across apps on iOS.
            let base = try NativeSessionClient.deviceHubLive(probeScreenshots: true)
            let vault = pairingVault
            let makeClient = { (id: UUID?, name: String) throws -> DeviceHubClient in
                let configuration = try DeviceHubTransportConfiguration(
                    controllerDisplayName: name, controllerModel: "Mac17,7",
                    remoteTargetPolicy: .authenticatedDevices)
                let native = RoutedNativeClient.wrap(base, route: route, diagnostics: routeRecorder, discoveryID: id)
                return DeviceHubClient.live(nativeSessions: native, configuration: configuration,
                    diagnostics: diagnostics.recorder, pairingPersistence: vault)
            }
            freshClient = makeClient
            client = try makeClient(nil, pairingHostName)
            devices = try await client!.pairedDevices()
            initialized = true
            message = "请保持 LocalDevVPN 开启。将通过所选路由验证配对。"
            await refreshRouteDiagnostics()
            startDiscovery()
        } catch {
            message = "无法准备连接。请检查设备 IP 和内置运行环境。"
        }
    }

    func applyRoute() async {
        guard !pairing, !connecting, !closing, !hasSession, !applyingRoute else { return }
        guard (try? ConnectionRoute(mode: routeMode, peer: vpnPeer)) != nil else {
            routeMessage = "请输入 LocalDevVPN 中的 IPv4 内网设备地址，可带 /32 后缀。"
            return
        }
        applyingRoute = true
        defer { applyingRoute = false }
        await availability.stop()
        client = nil
        initialized = false
        discoveryStarts = 0
        discoverySnapshots = 0
        transportEvents = []
        newRun()
        UserDefaults.standard.set(routeMode.rawValue, forKey: "probe.routeMode")
        UserDefaults.standard.set(vpnPeer, forKey: "probe.vpnPeer")
        await configureClient()
    }

    func refreshRouteDiagnostics() async {
        guard let routeDiagnostics else { return }
        let snapshot = await routeDiagnostics.snapshot()
        // An older client may still finish a verification while a route changes.
        guard self.routeDiagnostics === routeDiagnostics else { return }
        routeSnapshot = snapshot
        if snapshot.verificationSuccesses > 0 {
            routeMessage = "已通过此路由验证配对。连接后测试下一步。"
        } else if let event = snapshot.events.last, event.outcome == "failed" {
            routeMessage = "验证失败：\(event.code ?? "unknown")，阶段：\(event.stage ?? "unknown")。"
        } else {
            switch snapshot.path {
            case .direct: routeMessage = "已选择直连 Wi-Fi 路由以供对比。"
            case .tunnel: routeMessage = "发现 VPN 路由，等待配对验证…"
            case .localAddress: routeMessage = "这是接口地址。请填写 LocalDevVPN 的 Device IP，不要使用 Tunnel IP。"
            case .otherInterface: routeMessage = "流量未走 VPN，请打开 LocalDevVPN 并检查 Device IP。"
            case .unavailable: routeMessage = "等待查找设备。请保持 Wi-Fi 和 LocalDevVPN 开启。"
            }
        }
    }

    private let pairingVault = PairingPersistenceClient.live(
        descriptor: .pairingVault(service: "\(Bundle.main.bundleIdentifier ?? "PhoneProbe").pairing"))

    func pairingServiceName() async throws -> String {
        try await pairingVault.loadOrCreateControllerIdentity().identifier.rawValue.uuidString
    }

    func cancelPairing() async {
        guard pairing, let pairingTask else { return }
        // Claim the outcome synchronously before a queued expiration callback.
        if !pairedNow { pairingFailed(.cancelled) }
        pairingWork.finish(success: pairedNow)
        LocalPairing.allow(false)
        pairingTask.cancel()
        await pairingTask.value
    }

    private func recordPairing(detail: PairSetupFailure? = nil) {
        guard let attempt = pairingAttempt else { return }
        let reason = attempt.failure.map { ", " + $0.rawValue } ?? ""
        pairingSummary = "配对：\(attempt.phase.rawValue)\(reason)，\(attempt.elapsed()) 秒" +
            (backgrounded ? "（后台）" : "（前台）")
        if let detail {
            pairingSummary? += " [\(detail.stage.rawValue), \(detail.reason.rawValue)]"
        }
        let elapsed = backgroundStartedAt.map { max(0, Int(ProcessInfo.processInfo.systemUptime - $0)) }
        let remaining = UIApplication.shared.backgroundTimeRemaining
        let budget = backgrounded && remaining.isFinite && remaining >= 0 && remaining < 86400
            ? Int(remaining) : nil
        if attempt.failure != nil, let elapsed {
            pairingSummary? += " [后台 \(elapsed) 秒"
            if let budget { pairingSummary? += "，剩余 \(budget) 秒" }
            pairingSummary? += "]"
        }
        SkyPhoneAnalytics.trackPairing(attempt, backgrounded: backgrounded, detail: detail,
                                      backgroundSeconds: elapsed, remainingSeconds: budget,
                                      shortLease: backgroundLease != .invalid)
    }

    func pairingFailed(_ failure: PairingAttempt.Failure,
                       cancellationSource: PairingAttempt.CancellationSource = .cleanup) {
        if pairingAttempt?.fail(failure, cancellationSource: cancellationSource) == true {
            LocalPairing.allow(false)
            recordPairing()
        }
    }

    func pairingAdvanced(_ phase: PairingAttempt.Phase) {
        if pairingAttempt?.advance(to: phase) == true {
            pairingWork.update(phase)
            recordPairing()
        }
    }

    private let pairingWork = PairingBackgroundWork()

    func startPairing(discoveryOnly: Bool = false, journey: SetupJourney? = nil) {
        guard canStart, let client else { return }
        startDiscovery()
        newRun()
        needsPairingSaveRecovery = false
        LocalPairing.allow(false)
        pairingAttempt = discoveryOnly ? nil : PairingAttempt()
        recordPairing()
        pairedNow = false
        justPairedDevice = nil
        advertising = false
        pairing = true
        evidence.stage(.pairing, generation: evidence.generation)
        message = "在此 iPhone 的「设置 → 隐私与安全性 → 开发者模式」中选择 \(pairingHostName)。"
        let generation = evidence.generation
        if !discoveryOnly {
            pairingWork.start(journey: journey, granted: { [weak self] in
                guard let self, self.evidence.generation == generation else { return }
                self.pairingAttempt?.continuedProcessingGranted = true
                // The ordinary lease can expire independently of continued processing.
                self.endBackgroundLease()
            }, expired: { [weak self] in
                guard let self, self.evidence.generation == generation, self.pairing, !self.pairedNow else { return }
                self.interruptPairing(.backgroundExpired)
            })
        }
        pairingTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.evidence.generation == generation {
                    LocalPairing.allow(false)
                    self.pairingWork.finish(success: self.pairedNow)
                    if !self.pairedNow {
                        self.pairingFailed(Task.isCancelled ? .cancelled : .transport, cancellationSource: .taskCancelled)
                    }
                    self.pairing = false
                    self.endBackgroundLease()
                }
            }
            do {
                guard !Task.isCancelled else { return }
                for try await event in client.pair(PairingRequest()) {
                    guard !Task.isCancelled, evidence.generation == generation else { return }
                    switch event {
                    case .advertising:
                        advertising = true
                        journey?.record(.step(.advertising))
                        message = "已可发现配对服务，请在本机设置中打开开发者模式。"
                        if !discoveryOnly {
                            pairingAdvanced(.awaitingApproval)
                            journey?.record(.step(.approval))
                            updatePairingPermission()
                        }
                    case .waitingForCodeEntry:
                        // Reject a stale, code-based native binary.
                        throw DeviceHubError.pairingRejected
                    case .saving:
                        pairingAdvanced(.saving)
                        message = "正在将配对保存到应用钥匙串…"
                        journey?.record(.step(.saving))
                    case .paired(let device):
                        pairedNow = true
                        pairingAdvanced(.saved)
                        journey?.record(.step(.saved))
                        justPairedDevice = device
                        // Keep current discovery results: pairedDevices() only
                        // returns saved records with unavailable reachability.
                        if !devices.contains(where: { $0.id == device.id }) {
                            devices.append(device)
                        }
                        message = "配对已保存。请返回这里连接此 iPhone。"
                    }
                }
            } catch {
                if !Task.isCancelled, evidence.generation == generation {
                    if let detail = error as? PairSetupFailure {
                        fail(DeviceHubError.pairingRejected)
                        if pairingAttempt?.fail(.rejected) == true {
                            needsPairingSaveRecovery = detail.needsSaveRecovery
                            recordPairing(detail: detail)
                        }
                        return
                    }
                    fail(error)
                    switch lastFailure {
                    case .incorrectPairingCode: pairingFailed(.incorrectCode)
                    case .pairingTimedOut: pairingFailed(.timedOut)
                    case .pairingRejected: pairingFailed(.rejected)
                    case .peerAuthenticationFailed: pairingFailed(.authentication)
                    case .connectionLost: pairingFailed(.connectionLost)
                    case .secureConnectionFailed: pairingFailed(.secureConnectionFailed)
                    case .corruptPairingRecord: pairingFailed(.corruptRecord)
                    case .localNetworkDenied: pairingFailed(.localNetworkDenied)
                    default: pairingFailed(.transport)
                    }
                }
            }
        }
    }

    /// Discovery is owned by the model, not the view task or report sheet.
    func startDiscovery() {
        guard !replacingDiscovery, initialized, let client, !availability.isRunning else { return }
        discoveryStoppedByUser = false
        discoveryActive = true
        discoveryStarts += 1
        discoveryEndReason = nil
        discoveryMessage = "正在查找已配对的设备…"
        availability.start(source: { client.availability() }, onValue: { [weak self] snapshot in
            guard let self else { return }
            self.devices = snapshot
            self.discoverySnapshots += 1
            self.discoveryMessage = snapshot.contains(where: { $0.reachability == .reachable })
                ? "已找到可连接的配对设备。" : "正在查找已配对的设备…"
        }, onEnd: { [weak self] reason in
            guard let self else { return }
            self.discoveryActive = false
            self.discoveryEndReason = reason
            self.devices = self.devices.map { device in
                var copy = device
                copy.reachability = .unavailable
                return copy
            }
            self.discoveryMessage = reason == .cancelled
                ? "查找已取消，点「重新查找」恢复。"
                : "查找结束。请查看连接报告，或重新查找。"
            Task { [weak self] in await self?.refreshDiagnostics() }
        })
    }

    func refreshDiagnostics() async {
        await refreshRouteDiagnostics()
        if let nativeGeneration {
            mediaFailures = MediaFailureProbe.shared.snapshot(generation: nativeGeneration)
            decoderConfigurations = MediaFailureProbe.shared.decoderConfigurations(generation: nativeGeneration)
        }
        guard let diagnosticsRecorder else { return }
        let snapshot = await diagnosticsRecorder.snapshot()
        // Export only typed event metadata, never recorder context, identifiers,
        // addresses, pairing material, or screen contents.
        transportEvents = snapshot.events.suffix(24).map {
            TransportEvent(sequence: $0.sequence, timestamp: $0.timestamp,
                stage: $0.stage, kind: $0.kind, failureCode: $0.fields.failureCode)
        }
    }

    func connect(to device: DeviceSummary, extended: Bool = false) {
        guard canStart, let client else { return }
        guard discoveryActive,
              devices.contains(where: { $0.id == device.id && $0.reachability == .reachable }) else {
            message = "正在等待设备。配对已保留，暂未找到可用连接。"
            return
        }
        newRun()
        extendedRun = extended
        calculator.status = "manualSelectionMode"
        calculatorArmed = false
        connecting = true
        let generation = evidence.generation
        evidence.stage(.locating, generation: generation)
        message = "正在连接选中的配对设备…"
        connectTask = Task { [weak self] in
            guard let self else { return }
            do {
                let opened = try await client.connect(device.id)
                guard !Task.isCancelled, evidence.generation == generation else {
                    await opened.disconnect()
                    return
                }
                session = opened
                nativeGeneration = SessionGeneration(rawValue: opened.id.rawValue)
                connecting = false
                evidence.connect(generation: generation)
                eventsTask = Task { [weak self] in
                    do {
                        for try await update in opened.events {
                            guard !Task.isCancelled, let self,
                                  self.evidence.generation == generation,
                                  update.generation.rawValue == opened.id.rawValue else { return }
                            self.handle(update.event, generation: generation)
                        }
                        if !Task.isCancelled, let self, self.evidence.generation == generation {
                            await self.closeSession(generation: generation)
                        }
                    } catch {
                        if !Task.isCancelled, let self, self.evidence.generation == generation {
                            self.fail(error)
                            await self.closeSession(generation: generation)
                        }
                    }
                }
                framesTask = Task { [weak self] in
                    for await frame in opened.frames {
                        guard !Task.isCancelled, let self,
                              self.evidence.generation == generation,
                              frame.metadata.generation.rawValue == opened.id.rawValue else { return }
                        if self.parkedToken != 0 { continue }
                        self.previousFrameTime = self.latestFrame?.metadata.receivedAt ?? .distantPast
                        self.latestFrame = frame
                        self.liveFrameSignal?.yield(())
                        self.receivedFrameCount += 1
                        // Voice sessions consume the latest image directly. Skip
                        // development-only sample collection and target probes.
                        if self.liveFrameSignal != nil { continue }
                        if self.backgrounded, !self.evidence.ended,
                           let startedAt = self.backgroundStartedAt {
                            let delay = ProcessInfo.processInfo.systemUptime - startedAt
                            self.backgroundFrameTimings.append(delay)
                            self.backgroundFrameTimings = Array(self.backgroundFrameTimings.suffix(45))
                            // Keep one recent image from beyond the app-switch transition.
                            // It is memory-only and never included in the exported report.
                            if delay >= 2 {
                                self.backgroundSample = frame
                                self.backgroundSampleDelay = delay
                            }
                        }
                        if self.backgrounded && self.evidence.framesReceivedInBackground == 0 {
                            self.recordLifecycle(.firstBackgroundFrame)
                        }
                        self.evidence.image(generation: generation, whileBackgrounded: self.backgrounded)
                        if self.backgrounded { self.agentRun?.receive(frame, inputReady: self.inputReady) }
                        if self.extendedRun, let result = self.agentRun?.report.runner {
                            self.continuedWork.updateAgentProgress(resolvedDecisions: result.observations.filter { $0.resolvedSeconds != nil }.count, completed: result.status == .completed)
                        }
                        await self.checkSequence(frame, generation: generation)
                        guard !Task.isCancelled, self.evidence.generation == generation else { return }
                        await self.checkSelectedTap(frame, generation: generation)
                        guard !Task.isCancelled, self.evidence.generation == generation else { return }
                        if self.extendedRun && self.continuedWork.receivedImage(selectedInputFinished:
                            self.sequenceGate.stage == .complete ||
                            (self.selectedTap.commandAccepted && self.selectedTap.afterImageReceived &&
                            (self.selectedTap.commandBackgroundSeconds ?? 0) >= 60)) {
                            self.continuedWork.finish(success: true)
                            await self.closeSession(generation: generation)
                            self.message = "延长测试结束。请核对截图和报告，并确认计算器结果。"
                            return
                        }
                    }
                }
            } catch {
                if !Task.isCancelled, evidence.generation == generation {
                    connecting = false
                    fail(error)
                    if extendedRun { continuedWork.finish(success: false) }
                }
            }
        }
    }

    func runSelfTap(target: ProbeTargetControl) {
        guard !testing else { return }
        lastSelfTapBlocker = nil
        selfTapPassed = false
        let geometry = target.measure()
        targetGeometryStatus = geometry.status
        targetVisibleAtLastAttempt = geometry.status == .valid
        guard !backgrounded else {
            blockSelfTap("backgrounded", message: "请先返回 SkyPhone 再测试。未执行点击。")
            return
        }
        guard let session else {
            blockSelfTap("noSession", message: "请先连接此 iPhone。未执行点击。")
            return
        }
        guard inputReady else {
            blockSelfTap("inputNotReady", message: "输入通道尚未就绪，未执行点击。")
            return
        }
        guard let frame = latestFrame else {
            blockSelfTap("noFrame", message: "尚未收到画面，未执行点击。")
            return
        }
        guard frame.metadata.orientation == .portrait else {
            blockSelfTap("notPortrait", message: "画面不是竖屏。请竖直握持手机并重试。")
            return
        }
        guard let normalizedPoint = geometry.normalizedCenter else {
            switch geometry.status {
            case .unavailable, .invalidBounds:
                blockSelfTap("targetGeometryUnavailable", message: "无法确定目标位置，未执行点击。")
            case .occluded:
                blockSelfTap("targetOccluded", message: "目标被遮挡或已隐藏，未执行点击。")
            case .clipped:
                blockSelfTap("targetOffscreen", message: "请滚动到整个目标都可见后重试。")
            case .valid: break
            }
            return
        }
        guard ProbeChecks.isFresh(receivedAt: frame.metadata.receivedAt, now: Date()) else {
            blockSelfTap("staleFrame", message: "画面已过期，未执行点击。请重试。")
            return
        }
        testing = true
        let generation = evidence.generation
        let expectedChallenge = challenge
        evidence.stage(.verifyingSelfScreen, generation: generation)
        message = "正在核对随机标记。请勿手动点击目标。"
        probeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.evidence.generation == generation {
                    self.testing = false
                    self.pendingTap = nil
                }
            }
            do {
                let matches = try await Self.recognizeChallenge(frame, expected: expectedChallenge)
                guard !Task.isCancelled, evidence.generation == generation else { return }
                guard matches else {
                    blockSelfTap("markerNotFound", message: "画面中没有本轮标记，未执行点击。")
                    return
                }
                guard !backgrounded, !closing, inputReady, !evidence.ended else {
                    blockSelfTap("readinessChanged", message: "验证时应用或输入通道不可用，未执行点击。")
                    return
                }
                guard ProbeChecks.isFresh(receivedAt: frame.metadata.receivedAt, now: Date()) else {
                    blockSelfTap("frameExpiredDuringOCR", message: "验证标记时画面过期，未执行点击。")
                    return
                }
                let currentGeometry = target.measure()
                targetGeometryStatus = currentGeometry.status
                targetVisibleAtLastAttempt = currentGeometry.status == .valid
                guard currentGeometry == geometry else {
                    blockSelfTap("targetMovedDuringOCR", message: "验证时目标移动或不可用，未执行点击。")
                    return
                }
                evidence.verifySelfScreen(generation: generation)
                guard evidence.submitInput(generation: generation) else { return }
                let point = TargetPixelPoint(
                    x: Double(normalizedPoint.x) * Double(frame.image.width),
                    y: Double(normalizedPoint.y) * Double(frame.image.height))
                pendingTap = TapVerification(issued: ProcessInfo.processInfo.systemUptime)
                try await session.command(.tap(point))
                guard !Task.isCancelled, evidence.generation == generation else { return }
                pendingTap?.acknowledge(at: ProcessInfo.processInfo.systemUptime)
                while let tap = pendingTap, !tap.verified, tap.accepts(at: ProcessInfo.processInfo.systemUptime) {
                    try await Task.sleep(for: .milliseconds(40))
                }
                guard !Task.isCancelled, evidence.generation == generation else { return }
                guard pendingTap?.verified == true, !backgrounded, !evidence.ended,
                      !closing, target.measure() == geometry else {
                    blockSelfTap("unverified", message: "无法确认目标点击。请保持 SkyPhone 在前台并重试。")
                    return
                }
                evidence.receiveTargetActivation(generation: generation)
                selfTapPassed = true
                message = "已验证 SkyPhone 内的屏幕与触控，尚未测试其他应用。"
            } catch {
                if !Task.isCancelled, evidence.generation == generation {
                    blockSelfTap("checkFailed", message: "无法验证屏幕和触控，请检查手机控制并重试。")
                }
            }
        }
    }

    func cancelSelfTap() {
        probeTask?.cancel()
        pendingTap = nil
    }

    private func blockSelfTap(_ code: String, message: String) {
        lastSelfTapBlocker = code
        self.message = message
    }

    func testTargetActivated() {
        pendingTap?.observeActivation(at: ProcessInfo.processInfo.systemUptime)
    }

    func sceneChanged(isBackground: Bool, streamingAudio: Bool = false) {
        let returnedFromBackground = backgrounded && !isBackground
        if backgrounded != isBackground {
            backgrounded = isBackground
            backgroundStartedAt = isBackground ? ProcessInfo.processInfo.systemUptime : nil
            recordLifecycle(isBackground ? .enteredBackground : .enteredForeground)
        }
        backgrounded = isBackground
        updatePairingPermission()
        if isBackground, hasSession || pairing || connecting {
            if let started = backgroundStartedAt { agentRun?.beginBackground(at: started) }
            evidence.stage(.background, generation: evidence.generation)
            if !streamingAudio && (!extendedRun || !continuedWork.running) { beginBackgroundLease() }
        } else if !isBackground {
            if returnedFromBackground { agentRun?.cancel("returnedToForeground") }
            if returnedFromBackground { stopSequence("returnedToForegroundBeforeCompletion") }
            if returnedFromBackground, selectedGate.armed { disarmSelectedTap(status: "returnedBeforeTap") }
            if calculator.commandSubmitted && !calculator.resultVerified { calculator.status = "returnedBeforeVerification" }
            endBackgroundLease()
            if !discoveryStoppedByUser { startDiscovery() }
        }
    }

    @ObservationIgnored private var cellularGeneration: UUID?
    @ObservationIgnored private var parkedToken: UInt64 = 0
    @ObservationIgnored private var parkTimer: Task<Void,Never>?
    @ObservationIgnored private var parkPathSeen = false
    @ObservationIgnored private var parkMonitor: NWPathMonitor?
    @ObservationIgnored private var cellularRoute: UInt64 = 0
    @ObservationIgnored private var cellularPhone: String?
    // Close admission synchronously. A rapid Start must never see a ready
    // transport while its Swift executor is still draining on disconnect.
    func disconnectAfterLiveStop() {
        guard !closing else { return }
        connectTask?.cancel()
        closing = true
        inputReady = false
        cellularGeneration = nil
        Task { @MainActor in await self.stop() }
    }

    func stop() async {
        cellularGeneration = nil
        clearPark()
        LocalPairing.allow(false)
        agentRun?.cancel("stoppedByUser", notify: false)
        stopSequence("stoppedByUser")
        disarmSelectedTap(status: "stopped")
        calculatorArmed = false
        continuedWork.finish(success: false)
        closing = true
        discoveryStoppedByUser = true
        if pairing && !pairedNow { pairingFailed(.cancelled) }
        pairingWork.finish(success: pairedNow)
        pairingTask?.cancel()
        await availability.stop()
        let generation = evidence.generation
        connectTask?.cancel()
        probeTask?.cancel()
        eventsTask?.cancel()
        framesTask?.cancel()
        pairing = false
        connecting = false
        testing = false
        pendingTap = nil
        evidence.finish(generation: generation, cancelled: true)
        await closeSession(generation: generation)
        message = "已停止。记录只包含实际观察到的阶段。"
    }

    var report: String {
        struct Report: Encodable {
            let schema = 20
            let build = "20"
            let runtime = "device-hub-ios@1fcdfb0a6799b62f05625d0cbb359bec57256b94+probe-png-input-v2"
            let observationMode = "pngWithTapInput"
            let extendedRun: Bool
            let continuedWork: ContinuedWork.Snapshot
            let calculator: CalculatorEvidence
            let selectedTap: SelectedTapEvidence
            let sequence: SequenceEvidence
            let agentRun: OnDeviceAgentRun.Report?
            let backgroundObservationBeyond60Seconds: Bool
            let osVersion: String
            let evidence: ProbeEvidence
            let failure: DeviceHubError?
            let discoveryActive: Bool
            let discoveryStarts: Int
            let discoverySnapshots: Int
            let discoveryEndReason: AvailabilityObserver<[DeviceSummary]>.EndReason?
            let backgrounded: Bool
            let initialized: Bool
            let transportEvents: [TransportEvent]
            let mediaFailures: [MediaFailureProbe.Event]
            let backgroundFrameTimings: [Double]
            let backgroundSampleDelay: Double?
            let decoderConfigurations: [MediaFailureProbe.DecoderConfiguration]
            let lifecycleEvents: [LifecycleEvent]
            let route: RouteDiagnostics.Snapshot
            let pairedDeviceCount: Int
            let reachableDeviceCount: Int
            let inputReady: Bool
            let receivedFrameCount: Int
            let latestFrameAgeSeconds: Double?
            let latestFrameOrientation: ScreenOrientation?
            let lastSelfTapBlocker: String?
            let targetVisibleAtLastAttempt: Bool?
            let targetGeometryStatus: ProbeTargetGeometry.Status?
            let latestFrameKind: ScreenMetadata.Kind?
            let crossAppControlTested: Bool
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let payload = Report(extendedRun: extendedRun, continuedWork: continuedWork.snapshot,
            calculator: calculator, selectedTap: selectedTap, sequence: sequence, agentRun: agentRun?.report, backgroundObservationBeyond60Seconds: backgroundFrameTimings.contains { $0 >= 60 },
            osVersion: UIDevice.current.systemVersion, evidence: evidence, failure: lastFailure,
            discoveryActive: discoveryActive, discoveryStarts: discoveryStarts,
            discoverySnapshots: discoverySnapshots, discoveryEndReason: discoveryEndReason,
            backgrounded: backgrounded, initialized: initialized, transportEvents: transportEvents,
            mediaFailures: mediaFailures, backgroundFrameTimings: backgroundFrameTimings,
            backgroundSampleDelay: backgroundSampleDelay,
            decoderConfigurations: decoderConfigurations, lifecycleEvents: lifecycleEvents,
            route: routeSnapshot,
            pairedDeviceCount: devices.count,
            reachableDeviceCount: devices.filter { $0.reachability == .reachable }.count,
            inputReady: inputReady, receivedFrameCount: receivedFrameCount,
            latestFrameAgeSeconds: latestFrame.map { Date().timeIntervalSince($0.metadata.receivedAt) },
            latestFrameOrientation: latestFrame?.metadata.orientation,
            lastSelfTapBlocker: lastSelfTapBlocker,
            targetVisibleAtLastAttempt: targetVisibleAtLastAttempt,
            targetGeometryStatus: targetGeometryStatus, latestFrameKind: latestFrame?.metadata.kind,
            crossAppControlTested: (agentRun?.report.runner.inputs.isEmpty == false) || sequence.actions.contains(where: { $0.commandAttempted }) || selectedTap.commandAttempted || calculator.commandSubmitted)
        return (try? String(decoding: encoder.encode(payload), as: UTF8.self)) ?? "报告编码失败"
    }

    private func newRun() {
        agentRun?.cancel("replacedByNewRun", notify: false)
        agentRun = nil
        evidence = ProbeEvidence()
        runStartedAt = ProcessInfo.processInfo.systemUptime
        nativeGeneration = nil
        mediaFailures = []
        decoderConfigurations = []
        lifecycleEvents = []
        latestFrame = nil
        backgroundSample = nil
        backgroundSampleDelay = nil
        backgroundFrameTimings = []
        backgroundStartedAt = nil
        receivedFrameCount = 0
        calculator = CalculatorEvidence()
        sequence = SequenceEvidence()
        sequenceGate = SelectedSequenceGate(mode: .transportOnly)
        sequenceAcceptedAt = nil
        sequenceBackgroundEntry = nil
        sequenceIntermediate = nil
        sequenceResult = nil
        selectedTap = SelectedTapEvidence()
        selectedTap.targetSelected = selectedSignature != nil
        selectedGate = SelectedTapGate()
        selectedAcceptedAt = nil
        selectedBackgroundEntry = nil
        selectedResult = nil
        calculatorSentAt = nil
        calculatorZeroLayout = nil
        calculatorArmed = false
        lastSelfTapBlocker = nil
        targetVisibleAtLastAttempt = nil
        targetGeometryStatus = nil
        inputReady = false
        lastFailure = nil
        startupFailurePhase = nil
        selfTapPassed = false
        challenge = ProbeChecks.newChallenge()
    }

    private func handle(_ event: DeviceSessionEvent, generation: UUID) {
        switch event {
        case .phaseChanged(let phase):
            evidence.stage(ProbeEvidence.Stage(rawValue: phase.rawValue) ?? .locating, generation: generation)
            message = phase.title
        case .hidReadinessChanged(let readiness):
            inputReady = !closing && parkedToken == 0 && readiness == .ready
            if readiness == .unavailable {
                inputRevision &+= 1
                latestFrame = nil
                previousFrameTime = .distantPast
                liveFrameSignal?.yield(())
            }
            agentRun?.updateInputReadiness(inputReady)
        case .ended(let error):
            cellularGeneration = nil
            clearPark()
            agentRun?.cancel("sessionEnded", notify: false)
            stopSequence("sessionEndedBeforeCompletion")
            if selectedGate.armed { disarmSelectedTap(status: "sessionEndedBeforeTap") }
            if extendedRun && continuedWork.running { continuedWork.finish(success: false) }
            if let error { fail(error) }
            else if !evidence.backgroundLeaseExpired {
                message = "截屏测试结束，请检查后台样本和报告。"
            }
            evidence.finish(generation: generation, cancelled: false)
            inputReady = false
        default: break
        }
    }

    private func fail(_ error: Error) {
        recordLifecycle(.sessionFailed)
        lastFailure = error as? DeviceHubError
        if lastFailure == .secureConnectionFailed, hasSession, receivedFrameCount == 0, !evidence.observedImage,
           !backgrounded, !closing, startupFailurePhase == nil {
            let phase = SetupJourney.StartupPhase(rawValue:evidence.lastStage.rawValue) ?? .unknown
            startupFailurePhase = phase
            SkyPhoneAnalytics.startupInterrupted(phase, shared:localConnection.usingExistingRoute)
        }
        evidence.stage(.failed, generation: evidence.generation)
        if let error = lastFailure {
            if case .decoderFailed = error {
                message = "画面传输已停止。请查看报告中的错误，重新连接后再试。"
            } else {
                message = "\(error.userFacing.title). \(error.userFacing.message)"
            }
        } else {
            message = "此阶段的检测失败，无法确认已完成。"
        }
    }

    private func closeSession(generation: UUID) async {
        guard evidence.generation == generation else { return }
        cellularGeneration = nil
        clearPark()
        agentRun?.cancel("sessionEnded", notify: false)
        stopSequence("sessionEndedBeforeCompletion")
        if selectedGate.armed { disarmSelectedTap(status: "sessionEndedBeforeTap") }
        HomeRouteTrace.record("sessionEnded background=\(backgrounded) closing=\(closing)")
        recordLifecycle(.sessionEnded)
        if extendedRun && (continuedWork.running || continuedWork.pending) { continuedWork.finish(success: false) }
        closing = true
        inputReady = false
        let oldSession = session
        session = nil
        if oldSession != nil {
            inputRevision &+= 1
            latestFrame = nil
            previousFrameTime = .distantPast
            liveFrameSignal?.yield(())
        }
        framesTask?.cancel()
        endBackgroundLease()
        if let oldSession { await oldSession.disconnect() }
        // Avoid changing a new run while old transport teardown was awaiting.
        if evidence.generation == generation {
            evidence.finish(generation: generation, cancelled: false)
            closing = false
            HomeRouteTrace.record("closed background=\(backgrounded)")
        }
    }

    // Request time as the app resigns active, before Settings takes over.
    func prepareForSettings() {
        // Inactive also covers temporary interruptions. If the early request
        // fails, sceneChanged will check again at the actual background transition.
        if pairing && !pairedNow && !backgrounded && pairingAttempt?.failure == nil {
            pairingWork.prepareForSettings()
            beginBackgroundLease(preflight: true)
        }
    }

    func interruptWaitingForUnlock() {
        guard pairingAttempt?.phase == .awaitingApproval else { return }
        interruptPairing(.deviceLocked)
    }

    private func interruptPairing(_ reason: PairingAttempt.Failure) {
        guard pairing, !pairedNow, pairingAttempt?.failure == nil else { return }
        // A commit may have reached the vault before its acknowledgement.
        // Reconcile saved records on retry rather than replacing the challenge.
        if pairingAttempt?.phase == .saving { needsPairingSaveRecovery = true }
        pairingFailed(reason)
        pairingTask?.cancel()
    }

    private var leaseID: UUID?
    private func beginBackgroundLease(preflight: Bool = false) {
        guard !pairingWork.running, backgroundLease == .invalid else { return }
        let generation = evidence.generation
        let id = UUID()
        leaseID = id
        backgroundLease = UIApplication.shared.beginBackgroundTask(withName: "PhoneProbe") { [weak self] in
            Task { @MainActor in
                guard let self, self.leaseID == id, self.evidence.generation == generation else { return }
                self.recordLifecycle(.backgroundLeaseExpired)
                if self.pairing {
                    // A short lease expiring while the app is active cannot
                    // invalidate the pairing. Never tear down unrelated work.
                    if self.backgrounded || UIApplication.shared.applicationState == .background {
                        self.interruptPairing(.backgroundExpired)
                        self.pairingWork.finish(success: self.pairedNow)
                    }
                    self.endBackgroundLease()
                    return
                }
                self.evidence.expireBackgroundLease(generation: generation)
                self.connectTask?.cancel()
                self.probeTask?.cancel()
                self.eventsTask?.cancel()
                self.framesTask?.cancel()
                self.endBackgroundLease()
                await self.closeSession(generation: generation)
                self.message = "iOS 已结束后台运行时间，未能确认持续运行。"
            }
        }
        if backgroundLease == .invalid {
            leaseID = nil
            if !preflight && pairing && !pairedNow {
                interruptPairing(.backgroundDenied)
                pairingWork.finish(success: false)
            }
            return
        }
        recordLifecycle(.backgroundLeaseStarted)
    }

    private func recordLifecycle(_ kind: LifecycleEvent.Kind) {
        let remaining = UIApplication.shared.backgroundTimeRemaining
        lifecycleEvents.append(LifecycleEvent(kind: kind,
            elapsedSeconds: ProcessInfo.processInfo.systemUptime - runStartedAt,
            backgrounded: backgrounded, receivedFrames: receivedFrameCount,
            backgroundSecondsRemaining: remaining.isFinite && remaining >= 0 && remaining < 86400
                ? remaining : nil))
        lifecycleEvents = Array(lifecycleEvents.suffix(24))
    }

    private func endBackgroundLease() {
        guard backgroundLease != .invalid else { return }
        leaseID = nil
        UIApplication.shared.endBackgroundTask(backgroundLease)
        backgroundLease = .invalid
    }

    func updatePairingPermission() {
        LocalPairing.allow(backgrounded && pairing && pairingAttempt?.phase == .awaitingApproval &&
                           pairingAttempt?.failure == nil && pairingAttempt?.expired() == false)
    }

    nonisolated private static func recognizeChallenge(_ frame: RemoteDisplayFrame, expected: String) async throws -> Bool {
        try await Task.detached {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            try VNImageRequestHandler(cgImage: frame.image).perform([request])
            let observations = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            return ProbeChecks.containsChallenge(observations, challenge: expected)
        }.value
    }

    func selectTarget(frame: RemoteDisplayFrame, x: Double, y: Double) {
        guard !backgrounded, agentRun == nil, !sequenceGate.active, frame.metadata.orientation == .portrait,
              x.isFinite, y.isFinite, (0.03...0.75).contains(x), (0.42...0.90).contains(y),
              let signature = ScreenMatch.signature(frame.image),
              ScreenMatch.compare(signature, signature).matches else {
            message = "请在清晰的竖屏计算器图中选择数字 7 的中心。"
            return
        }
        disarmSelectedTap(status: "targetSelected")
        selectedReference = frame
        selectedPoint = CGPoint(x: x, y: y)
        selectedSignature = signature
        selectedTap.targetSelected = true
        message = "目标已保存。启动两次点击后，打开已清零的计算器并等待 15 秒。"
    }

    func armSelectedTap() {
        guard canArmSelectedTap else { message = selectedTapHint; return }
        let timing: SelectedTapGate.Timing = extendedRun ? .after60Seconds : .immediate
        if extendedRun && !continuedWork.requireSelectedInput() { message = "延长测试已结束，请重新开始。"; return }
        guard selectedGate.arm(generation: evidence.generation, timing: timing) else { return }
        selectedTap.minimumBackgroundSeconds = timing.earliest
        selectedTap.armed = true
        selectedTap.matchingFrames = 0
        selectedTap.status = "armedReturnToCalculator"
        message = extendedRun ? "后台 60 秒后将点击一次。请打开已清零的计算器，90 秒内不要触摸。" : "将点击一次。打开同一已清零的计算器，15 秒内不要触摸。"
    }

    func confirmSelectedResult() {
        guard selectedTap.commandAccepted, selectedTap.afterImageReceived else { return }
        selectedTap.userConfirmedZeroToSeven = true
        selectedTap.status = "userConfirmedZeroToSeven"
    }

    private func disarmSelectedTap(status: String) {
        selectedGate.disarm()
        selectedTap.armed = false
        if !selectedTap.commandAttempted { selectedTap.status = status }
    }

    private func checkSelectedTap(_ frame: RemoteDisplayFrame, generation: UUID) async {
        guard sequenceGate.stage == .idle, backgrounded, !evidence.ended, (!extendedRun || continuedWork.running),
              generation == evidence.generation, let reference = selectedSignature,
              let point = selectedPoint, let began = backgroundStartedAt else { return }
        let fresh = ProbeChecks.isFresh(receivedAt: frame.metadata.receivedAt, now: Date())
        let portrait = frame.metadata.orientation == .portrait
        if selectedTap.commandAttempted {
            if selectedTap.commandAccepted, !selectedTap.afterImageReceived, selectedBackgroundEntry == began,
               fresh, portrait, let accepted = selectedAcceptedAt,
               frame.metadata.receivedAt.timeIntervalSince(accepted) >= 1 {
                selectedResult = frame
                selectedTap.afterImageReceived = true
                selectedTap.afterImageBackgroundSeconds = ProcessInfo.processInfo.systemUptime - began
                if let image = ScreenMatch.signature(frame.image) {
                    selectedTap.afterImageChanged = !ScreenMatch.compare(reference, image).matches
                }
                if !selectedTap.userConfirmedZeroToSeven { selectedTap.status = "inspectAfterImage" }
            }
            return
        }
        guard selectedGate.armed else { return }
        let delay = ProcessInfo.processInfo.systemUptime - began
        if delay > selectedGate.timing.deadline {
            disarmSelectedTap(status: "matchingScreenTimedOut")
            if extendedRun { await closeSession(generation: generation) }
            return
        }
        let comparison = ScreenMatch.signature(frame.image).map { ScreenMatch.compare(reference, $0) }
        selectedTap.comparison = comparison
        let eligible = fresh && portrait && inputReady
        let submit = selectedGate.observe(generation: generation, eligible: eligible, matches: comparison?.matches == true, backgroundSeconds: delay)
        selectedTap.matchingFrames = selectedGate.matchingFrames
        selectedTap.status = delay < selectedGate.timing.earliest ? "waitingForMinimumBackgroundTime" :
            (eligible ? (comparison?.matches == true ? "matchingReference" : "screenDoesNotMatchReference") : "waitingForFreshInputReadyFrame")
        guard submit, let session else { return }
        // Mark the attempt before awaiting transport; never retry uncertain delivery.
        selectedTap.armed = false
        selectedTap.commandAttempted = true
        selectedTap.commandBackgroundSeconds = ProcessInfo.processInfo.systemUptime - began
        selectedTap.status = "sendingSelectedTap"
        selectedBackgroundEntry = began
        do {
            try await session.command(.tap(TargetPixelPoint(x: point.x * Double(frame.image.width),
                                                           y: point.y * Double(frame.image.height))))
            guard !Task.isCancelled, evidence.generation == generation else { return }
            selectedAcceptedAt = Date()
            selectedTap.commandAccepted = true
            selectedTap.status = "tapAcceptedAwaitingImage"
        } catch {
            if evidence.generation == generation { selectedTap.status = "commandFailedNoRetry" }
        }
    }

    func armSequence() {
        guard canArmSequence else { message = sequenceHint; return }
        guard sequenceGate.arm(generation: evidence.generation) else { return }
        syncSequence()
        message = "将在选定的 7 上点击两次。请打开已清零的计算器，15 秒内不要触摸。"
    }

    func confirmSequenceResult() {
        guard sequenceGate.stage == .complete, sequence.finalImageReceived,
              sequence.actions.allSatisfy({ $0.commandAccepted }), sequence.intermediateImageReceived else { return }
        sequence.userConfirmedZeroSevenSeventySeven = true
        sequence.status = "userConfirmedZeroSevenSeventySeven"
    }

    private func syncSequence() {
        if !sequence.userConfirmedZeroSevenSeventySeven { sequence.status = sequenceGate.stage.rawValue }
        sequence.consecutiveFreshFrames = sequenceGate.matchingFrames
        sequence.stopReason = sequenceGate.stopReason
    }

    private func stopSequence(_ reason: String) {
        guard sequenceGate.active else { return }
        sequenceGate.stop(reason)
        syncSequence()
    }

    private func checkSequence(_ frame: RemoteDisplayFrame, generation: UUID) async {
        guard sequenceGate.active, backgrounded, !evidence.ended, !extendedRun,
              generation == evidence.generation, let reference = selectedReference,
              let point = selectedPoint, let began = backgroundStartedAt else { return }
        if let entry = sequenceBackgroundEntry, entry != began { stopSequence("backgroundVisitChanged"); return }
        sequenceBackgroundEntry = began
        let now = Date()
        let delay = ProcessInfo.processInfo.systemUptime - began
        let decision = sequenceGate.observe(generation: generation, backgroundSeconds: delay,
            frameTimestamp: frame.metadata.receivedAt.timeIntervalSinceReferenceDate,
            eligible: ProbeChecks.isFresh(receivedAt: frame.metadata.receivedAt, now: now) &&
                frame.metadata.orientation == .portrait && inputReady &&
                frame.image.width == reference.image.width && frame.image.height == reference.image.height,
            afterAcceptance: sequenceAcceptedAt.map { frame.metadata.receivedAt.timeIntervalSince($0) >= 1 } ?? false,
            matchesZero: false, matchesSeven: false)
        syncSequence()
        if sequenceGate.stage == .stopped {
            await closeSession(generation: generation)
            return
        }
        switch decision {
        case .none: return
        case .captureFinalImage:
            sequenceResult = frame
            sequence.finalImageReceived = true
            sequence.actions[1].afterImageBackgroundSeconds = delay
            await closeSession(generation: generation)
            message = "两次点击均已接收，已截取两张画面。请核对并确认是否显示 77。"
        case .tap(let step):
            guard let session else { stopSequence("sessionUnavailable"); return }
            if step == 2 {
                sequenceIntermediate = frame
                sequence.intermediateImageReceived = true
                sequence.actions[0].afterImageBackgroundSeconds = delay
            }
            let index = step - 1
            sequence.actions[index].freshFramesBeforeCommand = sequenceGate.matchingFrames
            sequence.actions[index].commandAttempted = true
            sequence.actions[index].commandBackgroundSeconds = ProcessInfo.processInfo.systemUptime - began
            do {
                try await session.command(.tap(TargetPixelPoint(x: point.x * Double(frame.image.width),
                                                               y: point.y * Double(frame.image.height))))
                guard !Task.isCancelled, evidence.generation == generation else { return }
                let acceptedDelay = ProcessInfo.processInfo.systemUptime - began
                sequence.actions[index].commandAccepted = true
                sequence.actions[index].acceptedBackgroundSeconds = acceptedDelay
                sequenceAcceptedAt = Date()
                if !backgrounded || backgroundStartedAt != began { stopSequence("returnedDuringDelivery") }
                sequenceGate.acknowledge(generation: generation, step: step, accepted: true, backgroundSeconds: acceptedDelay)
            } catch {
                guard evidence.generation == generation else { return }
                sequenceGate.acknowledge(generation: generation, step: step, accepted: false,
                                         backgroundSeconds: ProcessInfo.processInfo.systemUptime - began)
            }
            syncSequence()
            if sequenceGate.stage == .stopped { await closeSession(generation: generation) }
        }
    }

    private func checkCalculator(_ frame: RemoteDisplayFrame, generation: UUID) async {
        guard calculatorArmed, (!extendedRun || continuedWork.running),
              backgrounded, inputReady, !evidence.ended,
              !calculator.resultVerified, let began = backgroundStartedAt,
              ProcessInfo.processInfo.systemUptime - began >= 3,
              frame.metadata.orientation == .portrait else { return }
        if let sent = calculatorSentAt, Date().timeIntervalSince(sent) > 12 {
            calculator.status = "resultNotVerified"
            return
        }
        do {
            let recognitionStarted = ProcessInfo.processInfo.systemUptime
            let reading = try await Task.detached {
                try CalculatorOCR.read(frame.image)
            }.value
            guard !Task.isCancelled, evidence.generation == generation, backgrounded,
                  calculatorArmed, (!extendedRun || continuedWork.running), !evidence.ended, inputReady else { return }
            calculator.recognition = reading.diagnostics
            calculator.recognitionDurationSeconds = ProcessInfo.processInfo.systemUptime - recognitionStarted
            guard ProbeChecks.isFresh(receivedAt: frame.metadata.receivedAt, now: Date()) else {
                calculator.staleRecognitionFrames += 1
                calculator.matchingZeroFrames = 0
                calculatorZeroLayout = nil
                if !calculator.commandSubmitted { calculator.status = "frameExpiredDuringRecognition" }
                return
            }
            guard let layout = reading.screen else {
                calculator.matchingZeroFrames = 0
                calculatorZeroLayout = nil
                if !calculator.commandSubmitted { calculator.status = "calculatorLayoutNotRecognized" }
                return
            }
            if calculator.commandSubmitted {
                if let sent = calculatorSentAt, frame.metadata.receivedAt > sent, layout.display == "7" {
                    calculator.resultVerified = true
                    calculator.status = "verifiedZeroToSeven"
                    calculator.verificationDelay = ProcessInfo.processInfo.systemUptime - began
                }
                return
            }
            guard layout.display == "0", let session else {
                calculator.status = "calculatorMustShowZero"
                calculator.matchingZeroFrames = 0
                calculatorZeroLayout = nil
                return
            }
            if let previous = calculatorZeroLayout,
               abs(previous.sevenX - layout.sevenX) < 0.015,
               abs(previous.sevenY - layout.sevenY) < 0.015 {
                calculator.matchingZeroFrames += 1
            } else { calculator.matchingZeroFrames = 1 }
            calculatorZeroLayout = layout
            guard calculator.matchingZeroFrames >= 2 else { return }
            // One semantic tap, once per connection. Never retry on ambiguous delivery.
            calculator.commandSubmitted = true
            calculator.status = "tapSubmitted"
            calculator.commandDelay = ProcessInfo.processInfo.systemUptime - began
            calculatorSentAt = Date()
            try await session.command(.tap(TargetPixelPoint(
                x: layout.sevenX * Double(frame.image.width),
                y: layout.sevenY * Double(frame.image.height))))
        } catch {
            if evidence.generation == generation {
                calculator.status = calculator.commandSubmitted ? "commandFailed" : "recognitionFailed"
                if let failure = error as? CalculatorOCR.Failure {
                    calculator.recognitionErrorStage = failure.stage
                    calculator.recognitionErrorCode = failure.code
                }
            }
        }
    }

}

// Only sessions that needed an offline bootstrap qualify. Stop drops all
// capture and input services. A new Start must reopen them and see a new frame.
extension ProbeModel {
    func allowCellularRestart() {
        cellularGeneration = evidence.generation
        cellularRoute = localConnection.manualStartGeneration
        cellularPhone = UserDefaults.standard.string(forKey:"glide.lastPhone")
    }

    private var canReuseCellularLink: Bool {
        cellularGeneration == evidence.generation && !closing && !backgrounded &&
        UIApplication.shared.applicationState == .active &&
        UIApplication.shared.isProtectedDataAvailable && localConnection.status == .connected &&
        !localConnection.usingExistingRoute && cellularRoute == localConnection.manualStartGeneration &&
        cellularPhone != nil && cellularPhone == UserDefaults.standard.string(forKey:"glide.lastPhone") &&
        !evidence.ended && session != nil
    }

    func parkCellularLink() -> Bool {
        guard parkedToken == 0, canReuseCellularLink else { return false }
        let token = skyphone_cellular_link(0, 0)
        guard token != 0, skyphone_cellular_link(token, 1) == 1 else { return false }
        parkedToken = token
        latestFrame = nil
        previousFrameTime = .distantPast
        inputReady = false
        let monitor = NWPathMonitor()
        parkMonitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            Task { @MainActor in
                guard let self, let monitor, self.parkMonitor === monitor else { return }
                if self.parkPathSeen || path.status != .satisfied || path.usesInterfaceType(.wifi) {
                    self.endCellularRestart()
                } else {
                    self.parkPathSeen = true
                }
            }
        }
        monitor.start(queue:DispatchQueue(label:"skyphone.cellular.restart"))
        parkTimer = Task { @MainActor [weak self] in
            let start = ContinuousClock.now
            while !Task.isCancelled {
                guard let self, self.parkedToken == token else { return }
                let elapsed = start.duration(to:.now)
                let idle = skyphone_cellular_link(token, 2) == 1
                guard self.canReuseCellularLink, elapsed < .seconds(45),
                      idle || elapsed < .seconds(3) else {
                    self.endCellularRestart()
                    return
                }
                try? await Task.sleep(for:.milliseconds(idle ? 500 : 100))
            }
        }
        return true
    }

    private func clearPark() {
        parkTimer?.cancel()
        parkTimer = nil
        parkMonitor?.cancel()
        parkMonitor = nil
        parkPathSeen = false
        parkedToken = 0
    }

    func endCellularRestart() {
        guard parkedToken != 0 else { return }
        cellularGeneration = nil
        clearPark()
        disconnectAfterLiveStop()
    }

    func resumeCellularLink() async throws -> Bool {
        let token = parkedToken
        guard token != 0 else { return false }
        let generation = evidence.generation
        for _ in 0..<30 where parkedToken == token && skyphone_cellular_link(token, 2) != 1 {
            try await Task.sleep(for:.milliseconds(100))
        }
        let path = await CellularStartup.Path.sample()
        try Task.checkCancellation()
        guard generation == evidence.generation, !backgrounded,
              UIApplication.shared.applicationState == .active else { throw CancellationError() }
        guard parkedToken == token else { return false }
        clearPark()
        let start = Date()
        if path == .cellular, canReuseCellularLink, skyphone_cellular_link(token, 3) == 1 {
            for _ in 0..<100 {
                guard !Task.isCancelled, canReuseCellularLink else { break }
                if readyToStream, let seen = latestFrame?.metadata.receivedAt, seen >= start {
                    return true
                }
                try? await Task.sleep(for:.milliseconds(60))
            }
        }
        if !closing, generation == evidence.generation { await stop() }
        try Task.checkCancellation()
        guard !backgrounded, UIApplication.shared.applicationState == .active else { throw CancellationError() }
        return false
    }
}
