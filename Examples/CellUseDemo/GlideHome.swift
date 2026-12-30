// SkyPhone 中文版：修改界面文字与本机提示。
import AVFAudio
import Combine
import NetworkExtension
import SwiftUI
import UserNotifications
import SafariServices
import UniformTypeIdentifiers

private struct ReplyVolumeWarning: View {
    @Environment(\.scenePhase) private var phase
    @State private var muted = AVAudioSession.sharedInstance().outputVolume == 0

    var body: some View {
        VStack {
            if muted {
                Label("请调高音量以收听回复。", systemImage: "speaker.slash.fill")
                    .font(.footnote)
                    .accessibilityIdentifier("spokenRepliesMuted")
                    .padding(.bottom, 8)
            }
        }
        .onReceive(AVAudioSession.sharedInstance().publisher(for: \.outputVolume)
            .map { $0 == 0 }.removeDuplicates().receive(on: DispatchQueue.main)) { muted = $0 }
        .onChange(of: phase) { _, next in
            if next == .active { muted = AVAudioSession.sharedInstance().outputVolume == 0 }
        }
    }
}

private struct ApprovalPage: Identifiable {
    let url: URL
    let id = UUID()
}

private struct ApprovalBrowser: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url:url)
    }
    func updateUIViewController(_ controller:SFSafariViewController,context:Context) {}
}

private struct PresentedReply: Identifiable {
    let id = UUID()
    let text: String
}

struct GlideHome: View {
    @Environment(\.openURL) private var openURL
    @State private var vpnChoice = VPNChoice(.session)
    @State private var model = ProbeModel()
    @State private var account = GlideAccount()
    @State private var live = GlideLive()
    @AppStorage(GlideLive.actionHintDismissedKey) private var actionHintDismissed = false
    @State private var updateStatus: TestFlightUpdate.Status?
    private var availableBuild: Int? { updateStatus?.bannerBuild(dismissed: dismissedBuild) }
    @State private var lastUpdateCheck: Date?
    @AppStorage("skyphone.dismissedTestFlightBuild") private var dismissedBuild = 0
    @State private var composing = false
    @AppStorage("glide.connectedOnce") private var returning = false
    @State private var reconnect: Task<Void,Never>?
    @State private var startCancellation: SkyPhoneAnalytics.SessionAttempt.Exit?
    @State private var cellularPathRevision: UInt64 = 0
    @State private var cellularStep: CellularStartup?
    @State private var retainedWiFiRetry = false
    @State private var cellularMessage = ""
    @AppStorage(PhoneSetupRecovery.key) private var recovery = PhoneSetupRecovery.none
    private var hasPhone: Bool { returning || model.phoneReady }
    private var canStart: Bool { recovery == .none && hasPhone }
    private var resumingSetup: Bool {
        recovery != .none && account.signedIn && !account.busy && !account.checkingAccess &&
        !needsInitialCheck && !account.skydiveAccessDenied && !account.needsAccessDecision &&
        !live.active && reconnect == nil && cellularStep == nil && !showVPNWarning
    }
    @State private var showAccessConfirmation = false
    @State private var login: Task<Void,Never>?
    @State private var settings = false
    @State private var initialVoice = ProcessInfo.processInfo.arguments.contains("showVoiceSettings")
    @State private var showSignInDetails = false
    @State private var showNotifications = false
    @State private var returnedFromSession = false
    @AppStorage(SessionNotifications.preference) private var alwaysNotify = true
    @State private var setup = false
    @State private var localTest = false
    @State private var restoreFailed = false
    @State private var finishingSetup = false
    private var choosingLogin: Bool { !account.signedIn && !account.busy }
    private var connectedBeforeSetup: Bool {
        account.signedIn && !hasPhone && recovery == .none && account.availability == .available && !account.checkingAccess &&
        !account.skydiveAccessDenied && !account.needsAccessDecision && !live.active && reconnect == nil
    }
    @State private var confirmAccountSwitch = false
    @State private var page: ApprovalPage?
    @State private var copied = false
    @AppStorage("skydive.shareConsent.v2") private var shortcutConsent = false
    @State private var share = false
    @State private var explainNotifications = false
    @State private var resumeAfterNotifications = false
    @State private var problem = ""
    @State private var phoneIssue: HomeReconnect?
    @State private var reconnectOnOpen = false

    // Unexpected loss itself sets closing while the old session drains.
    // Only user actions or a superseding flow should retire the baseline.
    // A previous session error does not invalidate a saved route. Observation
    // is read-only. Home still gives account and VPN decisions priority.
    private var watchingHomeRoute: Bool {
        returning && account.signedIn && !live.active && reconnect == nil && !setup &&
        !localTest && !settings && cellularStep == nil && recovery == .none &&
        problem.isEmpty && phoneIssue == nil
    }

    private func traceHomeRoute(_ event: String) {
        HomeRouteTrace.record("\(event) phase=\(phase) eligible=\(watchingHomeRoute) closing=\(model.closing) background=\(model.backgrounded) live=\(live.active) starting=\(reconnect != nil) setup=\(setup) settings=\(settings) test=\(localTest) recovery=\(recovery) problem=\(!problem.isEmpty) message=\(!live.message.isEmpty) timeout=\(live.sharingTimedOut) issue=\(phoneIssue != nil)")
    }

    private var homeIssue: HomeReconnect? {
        guard returning, offerSessionTest, problem.isEmpty, recovery == .none,
              account.availability != .unavailable else { return nil }
        return phoneIssue
    }
    @State private var expandedReply: PresentedReply?
    @State private var inbox = ReplyInbox.shared
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var textSize
    @ScaledMetric private var orbSize = 164.0
    private let ink = Color(red:0.09,green:0.16,blue:0.26)
    private let blue = Color(red:0.14,green:0.35,blue:0.88)
    private var needsInitialCheck: Bool {
        account.needsInitialCheck(returning:returning)
    }

    private func checkAccess(_ source: SkyPhoneAnalytics.AccessSource) async {
        let after403 = account.requiresAccessRecheck
        if let result = await account.checkAccess() {
            if source == .retry { live.clearSessionMessage() }
            SkyPhoneAnalytics.accessChecked(result,source:source,failure:account.accessFailure,after403:after403)
        }
    }

    private func recheckDeniedAccess() async {
        guard let result = await account.recheckDeniedAccess() else { return }
        live.clearSessionMessage()
        SkyPhoneAnalytics.denialRechecked(result,failure:account.accessFailure)
    }

    private var showVPNWarning: Bool {
        model.chatGPTUnreachable && !account.needsAccessDecision && !account.skydiveAccessDenied &&
        !account.checkingAccess && !needsInitialCheck &&
        !live.active && !account.busy && reconnect == nil && hasPhone && problem.isEmpty
    }

    // A normal Stop or hangup clears the session message. Keep access and
    // VPN recovery focused on their own actions, even after an earlier failure.
    private var offerSessionTest: Bool {
        guard hasPhone, account.signedIn, !account.busy, !account.checkingAccess,
              !needsInitialCheck, !account.skydiveAccessDenied, !account.needsAccessDecision,
              !account.requiresAccessRecheck, !showVPNWarning, cellularStep == nil,
              !live.active, reconnect == nil, !setup else { return false }
        if recovery != .none { return recovery == .verification }
        return problem.isEmpty ? (phoneIssue != nil || !live.message.isEmpty) : restoreFailed
    }

    private var accessConfirmation: some View {
        Label("已确认 Skydive 权限",systemImage:"checkmark.circle.fill")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color(red:0.02,green:0.43,blue:0.24))
            .fixedSize(horizontal:false,vertical:true)
    }

    private var skipArrival: Bool {
        account.checkingAccess || account.availability != nil ||
        reduceMotion || textSize.isAccessibilitySize || showsReply || live.active ||
        reconnect != nil || settings || setup || share || SkydiveLaunch.shared.pending != nil
    }

    private var title: String {
        if reconnect != nil { return "准备中…" }
        if live.connected {
            if live.reconnectingPhone { return "正在重新连接 iPhone…" }
            if let issue = live.issue { return issue.title }
            if live.paused { return "已暂停" }
            if live.speech.playing { return "正在朗读" }
            if live.quietInput { return "未检测到声音" }
            if let note = live.note {
                switch note.kind {
                case .reply: return "回复"
                case .done: return "完成"
                case .help: return "需要协助"
                case .progress: return "正在处理"
                }
            }
            return live.audioReady ? "正在聆听" : "正在连接…"
        }
        if live.active { return "正在连接…" }
        if account.busy { return account.code.isEmpty ? "正在连接…" : "请在 OpenAI 确认" }
        if showVPNWarning { return "请检查网络连接" }
        if !account.signedIn { return "连接 ChatGPT" }
        if account.checkingAccess || needsInitialCheck { return "正在检查 Skydive 权限…" }
        if resumingSetup { return "完成手机设置" }
        if connectedBeforeSetup { return "已连接 ChatGPT" }
        if account.skydiveAccessDenied { return "ChatGPT 拒绝了会话" }
        if account.availability == .unavailable { return "Skydive 暂不可用" }
        if account.needsAccessDecision { return "无法确认权限" }
        if let homeIssue { return homeIssue.title }
        return canStart ? "准备好了吗？" : "连接此 iPhone"
    }
    private var sharingDisclosure: String {
        "OpenAI 可以听到你的声音，并看到整个屏幕。"
    }
    private var subtitle: String {
        if reconnect != nil { return "连接时请保持 iPhone 竖直。" }
        if showVPNWarning { return model.vpnRecoveryHint }
        if resumingSetup { return recovery.guidance }
        if live.reconnectingPhone { return "控制已暂停，仍可停止共享。" }
        if let homeIssue { return homeIssue.detail }
        if let issue = live.issue { return issue.hint }
        if live.active { return live.quietInput || live.paused ? live.message : live.note?.text ?? live.message }
        if account.busy {
            if account.code.isEmpty { return "请在 OpenAI 完成登录。" }
            return copied ? "在 OpenAI 页面粘贴代码并批准，然后点「完成」返回。" : "一键复制代码并打开 OpenAI。"
        }
        if !account.signedIn {
            return canStart ? "请选择用于 SkyPhone 的账号。" : "登录以检查 Skydive 使用权限。"
        }
        if connectedBeforeSetup { return "先设置手机控制，即可使用语音指令。" }
        if account.checkingAccess || needsInitialCheck { return "当前未共享屏幕和麦克风。" }
        if account.skydiveAccessDenied {
            switch account.denialCheck {
            case .unavailable: return "此账号暂时无法使用 Skydive。请切换账号或稍后再查。"
            case .unknown: return account.accessFailure?.hint ?? "无法确认 Skydive 权限。请检查网络后重试。"
            case .saveFailed: return "无法保存检查结果，请解锁 iPhone 后重试。"
            case nil where account.showSessionHelp:
                return "权限检查已通过，但 ChatGPT 再次拒绝会话（HTTP 403）。请保留配对，稍后重试，或在「设置」中点「发送反馈」。"
            default: return "ChatGPT 拒绝了本次会话（HTTP 403）。请重新检查 Skydive 权限或切换账号。"
            }
        }
        if account.availability == .unavailable {
            return "当前 ChatGPT 账号暂时无法使用 Skydive，请切换账号或稍后再试。"
        }
        if account.needsAccessDecision, let failure = account.accessFailure { return failure.hint }
        if account.requiresAccessRecheck {
            return "ChatGPT 拒绝了会话（HTTP 403）。请换用能访问 ChatGPT 的网络，再检查权限。"
        }
        if account.needsAccessDecision {
            return "请检查网络后重试。如果继续，将在开始会话时确认权限。"
        }
        return canStart ? sharingDisclosure : "设置屏幕共享和触控。"
    }
    private var showsReply: Bool {
        live.active && live.note != nil && live.issue == nil && !live.quietInput && !live.paused
    }

    private var actionTitle: String {
        if reconnect != nil { return "取消" }
        if account.busy { return "取消登录" }
        if !account.signedIn { return "使用 ChatGPT 继续" }
        if account.checkingAccess || needsInitialCheck { return "正在检查权限…" }
        if account.skydiveAccessDenied {
            return account.showSessionHelp ? "排查会话问题" : "重新检查权限"
        }
        if account.availability == .unavailable { return "切换 ChatGPT 账号" }
        if account.needsAccessDecision { return "重新检查" }
        if recovery != .none { return "继续设置" }
        return canStart ? "开始共享" : "设置手机控制"
    }

    private func handleShortcut() {
        guard phase == .active, SkydiveLaunch.shared.consume() else { return }
        guard cellularStep == nil, !live.active, reconnect == nil, !account.busy, !setup, !localTest,
              !share, !explainNotifications, !resumeAfterNotifications, !inbox.presented, page == nil else { return }
        account.restoreIfNeeded()
        guard !account.skydiveAccessDenied, !account.needsAccessDecision, !needsInitialCheck else { return }
        if settings {
            settings = false
            problem = canStart ? "已关闭设置。准备好后点「开始共享」。" : ""
            return
        }
        beginSharing(fromShortcut:true)
    }

    private func startLogin(usingCode: Bool) {
        guard choosingLogin, login == nil else { return }
        SkyPhoneAnalytics.gate(.signInPrompt)
        problem = ""
        login = Task { @MainActor in
            defer { login = nil }
            copied = false
            SkyPhoneAnalytics.gate(.login, codeLogin:usingCode)
            do {
                if usingCode { try await account.login() }
                else { try await account.browserLogin(browser: SharedBrowser.current()) }
                SkyPhoneAnalytics.gate(.signedIn, codeLogin:usingCode)
                await checkAccess(usingCode ? .code : .browser)
            } catch {
                let cancelled = Task.isCancelled || error is CancellationError
                SkyPhoneAnalytics.gate(.blocked, reason:cancelled ? .signInCancelled : .signInFailed, codeLogin:usingCode)
                if !cancelled { problem = error.localizedDescription }
            }
        }
    }

    private func beginSharing(fromShortcut: Bool) {
        // Check access on the current network before starting phone or VPN setup.
        if !account.signedIn {
            // A shortcut may surface login but must never initiate authorization.
            if !fromShortcut { startLogin(usingCode:false) }
        }
        else if account.checkingAccess || needsInitialCheck { return }
        else if account.skydiveAccessDenied {
            guard !fromShortcut else { return }
            if account.showSessionHelp {
                openURL(URL(string: "https://skyphone.anandxyz.chatgpt.site/troubleshooting.html#session")!)
            } else {
                Task { await recheckDeniedAccess() }
            }
        }
        else if account.availability == .unavailable { confirmAccountSwitch = true }
        else if account.needsAccessDecision { Task { await checkAccess(.retry) } }
        else if homeIssue != nil {
            guard !fromShortcut else { return }
            reconnectOnOpen = true
            setup = true
        }
        else if !canStart { problem = ""; setup = true }
        else if fromShortcut && !shortcutConsent { SkyPhoneAnalytics.gate(.share); share = true }
        else { startSession() }
    }

    // The View captured by a Task can have an old environment phase.
    // Keep ownership of this one explicit start across brief system overlays.
    // Background and Cancel both cancel reconnect, even on a rapid return.
    private func waitForActiveStart() async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while UIApplication.shared.applicationState == .inactive && !model.backgrounded {
            guard ContinuousClock.now < deadline else { return false }
            do { try await Task.sleep(for:.milliseconds(50)) }
            catch { return false }
        }
        return !Task.isCancelled && !model.backgrounded && UIApplication.shared.applicationState == .active
    }

    // Control Center can change radios during a sample or while we wait
    // for the app to return. Allow one fresh reading after an interruption.
    private func recoveryPath(for step: CellularStartup) async -> CellularStartup.Path? {
        for _ in 0..<2 {
            guard await waitForActiveStart(), cellularStep == step else { return nil }
            let revision = cellularPathRevision
            let path = await CellularStartup.Path.sample()
            guard !Task.isCancelled, !model.backgrounded, cellularStep == step else { return nil }
            if revision == cellularPathRevision, UIApplication.shared.applicationState == .active {
                return path
            }
        }
        return nil
    }

    private func cancelCellularStartup() {
        reconnect?.cancel()
        cellularStep = nil
        problem = CellularStartup.restoreHint
        if reconnect == nil && !model.closing && !live.active && (model.hasSession || model.discoveryActive) {
            reconnect = Task { @MainActor in
                defer { reconnect = nil }
                await model.stop()
            }
        }
    }

    private func continueCellularStartup(_ switching: Bool = false) {
        guard let step = cellularStep, reconnect == nil, phase == .active, !live.active else { return }
        cellularMessage = ""
        reconnect = Task { @MainActor in
            defer { reconnect = nil }
            guard let path = await recoveryPath(for: step) else {
                cancelCellularStartup()
                if !model.closing && !live.active { await model.stop() }
                return
            }
            guard step.accepts(path) else {
                cellularMessage = step == .pause
                    ? "请保持飞行模式开启并关闭 Wi-Fi，或关闭蜂窝数据，然后重试。"
                    : "重新联网后，再点「开始共享」。"
                return
            }
            guard account.signedIn, !account.checkingAccess, !account.busy,
                  !account.skydiveAccessDenied, !account.needsAccessDecision, !needsInitialCheck,
                  !model.backgrounded, !live.active else {
                cellularStep = nil
                problem = CellularStartup.restoreHint
                if !model.closing && !live.active { await model.stop() }
                return
            }

            if step == .resume {
                cellularStep = nil
                guard model.readyToStream, model.localConnection.status == .connected else {
                    restoreFailed = true
                    problem = "手机控制已中断，点「开始共享」重新连接。"
                    if !model.closing { await model.stop() }
                    return
                }
                if path == .cellular { model.allowCellularRestart() }
                model.checkVPNReachability()
                let meter = Task { await account.usage() }
                live.start(model,account,meter:meter,tappedAt:ProcessInfo.processInfo.systemUptime,attempt:.init(.cellularResume))
                return
            }

            // Restore only the previously approved local route. Never prompt
            // for a different VPN or launch voice during the offline step.
            let saved = UserDefaults.standard.string(forKey:"glide.lastPhone")
            var stage: PhoneCheck?
            do {
                guard model.localConnection.status == .connected else { throw GlideReconnectError.tunnel }
                try await model.restorePhone(check: { stage = $0 })
                guard await waitForActiveStart(), !Task.isCancelled, !model.backgrounded,
                      cellularStep == .pause, model.readyToStream else { throw CancellationError() }
                cellularStep = .resume
            } catch {
                // Preserve the prompt once on an early manual retry. No automatic
                // connection, VPN change or sharing when Wi-Fi becomes available.
                var retain = false
                if switching, !retainedWiFiRetry, path == .wifi, stage == .discovery,
                   (error as? DiscoveryIssue) == .verificationFailed,
                   let saved, !saved.isEmpty, !Task.isCancelled {
                    retain = CellularStartup.eligible(await model.verification(for:saved)?.1)
                }
                if !model.closing && !live.active { await model.stop() }
                guard !Task.isCancelled, cellularStep == .pause else { return }
                if retain, phase == .active, !model.backgrounded, !model.closing,
                   !live.active, model.localConnection.status == .connected,
                   !model.localConnection.usingExistingRoute,
                   saved == UserDefaults.standard.string(forKey:"glide.lastPhone") {
                    retainedWiFiRetry = true
                    return
                }
                cellularStep = nil
                problem = path == .wifi
                    ? "无法重新连接手机。请检查 Wi-Fi 后重试。"
                    : "请关闭飞行模式或开启蜂窝数据，连接 Wi-Fi 后重试。"
            }
        }
    }

    private func startSession(checkNotifications: Bool = true) {
        guard cellularStep == nil, canStart else { return }
        guard reconnect == nil, !live.active, account.signedIn, !account.skydiveAccessDenied, !account.needsAccessDecision, !needsInitialCheck else { return }
        problem = ""
        restoreFailed = false
        phoneIssue = nil
        live.clearSessionMessage()
        startCancellation = nil
        reconnect = Task { @MainActor in
            defer { reconnect = nil }
            if checkNotifications && alwaysNotify {
                let settings = await UNUserNotificationCenter.current().notificationSettings()
                guard await waitForActiveStart(), !Task.isCancelled else {
                    if !Task.isCancelled { problem = "保持 SkyPhone 打开，点「开始共享」重试。" }
                    return
                }
                if settings.authorizationStatus == .notDetermined {
                    explainNotifications = true
                    return
                }
            }
            guard !Task.isCancelled else { return }
            SkyPhoneAnalytics.gate(.start)
            let attempt = SkyPhoneAnalytics.SessionAttempt(.standard)
            var exit: SkyPhoneAnalytics.SessionAttempt.Exit? = .restoreInterrupted
            defer { if let exit { attempt.interrupted(startCancellation ?? exit) } }
            var lastCheck: PhoneCheck?
            let tap = ProcessInfo.processInfo.systemUptime
            do {
                guard !Task.isCancelled else { return }
                let meter = Task { await account.usage() }
                do {
                    if try await !model.resumeCellularLink() {
                        try await model.restorePhone(confirmSwitch: {
                            let accepted = await vpnChoice.confirm()
                            if !accepted && !Task.isCancelled { exit = .vpnDismissed; recovery = .vpn }
                            return accepted
                        }, onConflict: { model in
                            let accepted = await vpnChoice.recover(model)
                            if !accepted && !Task.isCancelled { exit = .vpnDismissed; recovery = .vpn }
                            return accepted
                        }, check: { lastCheck = $0 })
                    }
                }
                catch { meter.cancel(); throw error }
                let active = await waitForActiveStart()
                guard active, !Task.isCancelled, !model.backgrounded, !live.active,
                      account.signedIn, !account.skydiveAccessDenied else {
                    if !Task.isCancelled {
                        if model.backgrounded || UIApplication.shared.applicationState == .background {
                            exit = .backgrounded
                            problem = "启动中断。保持 SkyPhone 打开，再点「开始共享」。"
                        } else if !active {
                            exit = .inactiveTimeout
                            problem = "保持 SkyPhone 打开，点「开始共享」重试。"
                        } else {
                            exit = .eligibilityChanged
                        }
                    }
                    meter.cancel()
                    if !model.closing && !live.active { await model.stop() }
                    return
                }
                exit = nil
                live.start(model,account,meter:meter,tappedAt:tap,attempt:attempt)
            } catch {
                guard !Task.isCancelled else { return }
                if error is CancellationError {
                    if exit == .restoreInterrupted {
                        problem = "手机控制已中断，点「开始共享」重新连接。"
                    }
                    return
                }
                exit = .restoreFailed
                SkyPhoneAnalytics.gate(.blocked, reason:.restoreFailed)
                defer { restoreFailed = !problem.isEmpty && !Task.isCancelled }
                if let issue = error as? DiscoveryIssue {
                    if issue == .verificationFailed,
                       let id = UserDefaults.standard.string(forKey:"glide.lastPhone"),
                       CellularStartup.eligible(await model.verification(for:id)?.1),
                       await CellularStartup.Path.sample() == .cellular,
                       await waitForActiveStart(), !Task.isCancelled, !model.backgrounded,
                       model.localConnection.status == .connected, !live.active {
                        cellularMessage = ""
                        exit = .cellularRecovery
                        retainedWiFiRetry = false
                        cellularStep = .pause
                        return
                    }
                    // Only persist a failure after ruling out cellular recovery.
                    guard !Task.isCancelled else { return }
                    if let step = PhoneSetupRecovery(issue:issue) { recovery = step }
                    else { problem = issue.guidance }
                    return
                }
                switch error as? GlideReconnectError {
                case .pairing, .choose: setup = true
                case .tunnel: recovery = .vpn
                case .network: problem = "请检查 Wi-Fi 和 SkyPhone 的本地网络权限后重试。"
                case .busy: problem = "手机控制正忙，请稍后重试。"
                default:
                    switch model.lastFailure {
                    case .peerAuthenticationFailed, .pairingRejected: recovery = .pairAgain
                    case .needsPairing, .corruptPairingRecord:
                        problem = "无法验证配对。请打开「设置」中的「手机控制」重新配对。"
                    case .developerImageUnavailable, .developerImageIncompatible:
                        problem = "打开「设置 → 手机控制 → 重新连接 → 准备 iPhone」安装开发者映像。"
                    case .developerModeDisabled: problem = "请在系统「设置 → 隐私与安全性」中开启开发者模式。"
                    case .secureConnectionFailed: recovery = .verification
                    case .deviceLocked: problem = "请解锁这台 iPhone 后重试。"
                    default:
                        phoneIssue = HomeReconnect(check:lastCheck, routeChanged:model.localConnection.status != .connected)
                    }
                }
            }
        }
    }

    private func openLiveReply() {
        if let note = live.unreadUpdate ?? live.note {
            live.markUpdateRead()
            if let saved = inbox.items.first, saved.note == note { inbox.open(saved.id) }
            else { expandedReply = PresentedReply(text:note.text) }
        } else {
            inbox.open(inbox.items.first?.id)
        }
    }

    private var sessionControls: some View {
        let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing:10)) : AnyLayout(HStackLayout(spacing:10))
        return layout {
            if live.streaming, live.ownerPrompt == nil {
                Button { composing.toggle() } label: {
                    Image(systemName:composing ? "keyboard.chevron.compact.down" : "keyboard")
                        .frame(width:46,height:46).background(blue.opacity(0.08),in:Circle())
                }
                .accessibilityLabel(composing ? "收起键盘" : "输入消息")
            }
            if live.connected {
                Button {
                    if live.paused { live.resumeFromButton(model) } else { live.pause() }
                } label: {
                    Label(live.needsUnmute ? "取消静音并继续" : live.paused ? "继续" : "暂停",
                          systemImage:live.paused ? "play.fill" : "pause.fill")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal,20).padding(.vertical,10)
                        .frame(minWidth:100,minHeight:46)
                        .background(blue.opacity(0.08),in:Capsule())
                        .contentShape(Capsule())
                }
            }
            Button {
                live.stop(allowCellularRestart:true)
            } label: {
                Label("停止",systemImage:"stop.fill")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal,20).padding(.vertical,10)
                    .frame(minWidth:100,minHeight:46)
                    .background(blue.opacity(0.08),in:Capsule())
                    .contentShape(Capsule())
            }
            .accessibilityLabel("结束会话")
        }
        .buttonStyle(.plain)
    }

    var body: some View {
        GeometryReader { geo in
            let compact = geo.size.height < 690 || textSize >= .xxLarge
            let replySpacing = compact ? 20.0 : min(56,geo.size.height * 0.07)
            let prioritizeVPNCheck = showVPNWarning && account.signedIn && model.possibleVPNConflict
            let primaryTitle = prioritizeVPNCheck ? (model.checkingVPN ? "正在检查…" : "重新检查") : (homeIssue == nil ? actionTitle : "重新连接")
            let readyToShare = canStart && account.signedIn && !live.active && reconnect == nil &&
                !account.busy && !account.needsAccessDecision && !account.skydiveAccessDenied &&
                !showVPNWarning && live.issue == nil && !account.checkingAccess && !needsInitialCheck
            let content = VStack(spacing:0) {
                HStack(spacing:7) { Image("SkydiveMark").resizable().frame(width:23,height:23); Text("SkyPhone") }.font(.title2.bold()).padding(.top,compact ? 16 : 26)
                    .frame(maxWidth:.infinity)
                    .overlay(alignment:.topLeading) {
                        if account.signedIn {
                            Button { inbox.open() } label: {
                                Image(systemName:"bubble.left.and.text.bubble.right").font(.title3).padding(12)
                            }.accessibilityLabel("回复记录").padding(.top,14).disabled(reconnect != nil)
                        } else if choosingLogin {
                            Button { showSignInDetails = true } label: {
                                Image(systemName:"info.circle").font(.title3)
                                    .frame(width:44,height:44).contentShape(Rectangle())
                            }.accessibilityLabel("关于登录").padding(.top,14)
                        }
                    }
                    .overlay(alignment:.topTrailing) {
                        Button { settings = true } label: {
                            Image(systemName:"gearshape").font(.title3)
                                .frame(width:44,height:44)
                                .contentShape(Rectangle())
                        }.accessibilityLabel("设置")
                        .padding(.top,14).disabled(account.busy || account.checkingAccess || reconnect != nil)
                    }
                if let build = availableBuild, !live.active,
                   reconnect == nil, !account.busy, !showVPNWarning, cellularStep == nil {
                    HStack(spacing: 8) {
                        Link(destination: TestFlightUpdate.invitation) {
                            Label("TestFlight 已有构建版本 \(build)", systemImage: "arrow.down.circle")
                                .font(.subheadline.weight(.medium))
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        Button { dismissedBuild = build } label: {
                            Image(systemName: "xmark").frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("忽略构建版本 \(build) 的更新")
                    }
                    .padding(.leading, 12)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))
                    .padding(.top, 10)
                }
                if !showsReply {
                    Spacer(minLength:compact ? 12 : 30)
                }
                let d = min(orbSize,geo.size.width*0.46,geo.size.height*(compact ? 0.15 : 0.25))
                if showVPNWarning {
                    Image("LaunchBloom").resizable().frame(width:d * 0.8,height:d * 0.8)
                        .overlay(alignment:.bottomTrailing) {
                            Image(systemName:"network.slash").font(.title2.bold())
                                .foregroundStyle(ink).padding(10)
                                .background(Color(red:1,green:0.93,blue:0.78),in:Circle())
                                .overlay { Circle().strokeBorder(.white,lineWidth:2) }
                        }.accessibilityHidden(true)
                } else {
                    SkydiveBloom(size:d,listening:live.streaming,
                                 visible:!setup && !settings && page == nil && !share && !account.busy && !confirmAccountSwitch)
                        .scaleEffect(reduceMotion ? 1 : (live.streaming ? 1.055 : (live.active || reconnect != nil ? 0.96 : 1)))
                        .animation(reduceMotion ? nil : .spring(duration:0.45,bounce:0.19),value:live.streaming)
                        .animation(reduceMotion ? nil : .easeInOut(duration:0.22),value:live.active || reconnect != nil)
                        .overlay(alignment:.bottomTrailing) {
                            if connectedBeforeSetup {
                                Image(systemName:"checkmark.circle.fill")
                                    .symbolRenderingMode(.palette).foregroundStyle(.white,Color(red:0.05,green:0.54,blue:0.35))
                                    .font(.system(size:d * 0.27)).padding(3).background(.white,in:Circle())
                                    .accessibilityHidden(true)
                            } else if (account.skydiveAccessDenied || account.availability == .unavailable) && !live.active {
                                let badgeSize = d * 0.23
                                Image(systemName:"xmark")
                                    .font(.system(size:badgeSize * 0.39,weight:.bold))
                                    .foregroundStyle(Color(red:0.48,green:0.27,blue:0.05))
                                    .frame(width:badgeSize,height:badgeSize)
                                    .background(Color(red:1,green:0.93,blue:0.78),in:Circle())
                                    .overlay { Circle().strokeBorder(.white,lineWidth:2) }
                                    .padding([.trailing,.bottom],d * 0.05)
                                    .accessibilityHidden(true)
                            }
                        }
                        .modifier(SkydiveArrival(size:d, viewport:geo.size, insets:geo.safeAreaInsets, skip:skipArrival))
                        .zIndex(1)
                        .padding(.vertical,showsReply ? replySpacing : 0)
                }
                Text(title)
                    .font(showsReply ? .headline : .system(size:30,weight:.bold))
                    .tracking(showsReply ? 0 : -0.9)
                    .frame(maxWidth:showsReply ? 320 : nil,alignment:showsReply ? .leading : .center)
                    .padding(.top,showsReply ? 0 : compact ? 16 : 40)
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : .easeInOut(duration:0.2),value:title)
                let subtitleText = Text(verbatim:subtitle)
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : .easeInOut(duration:0.2),value:subtitle)
                    .font(.body).lineSpacing(3).foregroundStyle(ink.opacity(0.73))
                    .multilineTextAlignment(showsReply ? .leading : .center)
                    .frame(maxWidth:readyToShare ? 350 : 320,alignment:showsReply ? .leading : .center)
                    .fixedSize(horizontal:false,vertical:true)
                Group {
                    if showsReply {
                        let reply = subtitleText
                            .privacySensitive()
                            .accessibilityIdentifier("session-reply")
                        if textSize.isAccessibilitySize {
                            reply
                        } else {
                            ViewThatFits(in:.vertical) {
                                reply
                                ScrollView { reply }.frame(maxWidth:320)
                            }
                            .frame(maxHeight:geo.size.height * 0.26)
                        }
                    } else {
                        subtitleText
                    }
                }.padding(.top,12)
                if live.streaming, !actionHintDismissed, !composing, live.ownerPrompt == nil,
                   title == "正在聆听", subtitle == GlideLive.listeningPrompt {
                    Text("“打开时钟，设置五分钟的计时器。”")
                        .font(.subheadline.italic()).foregroundStyle(ink.opacity(0.7))
                        .padding(.top,14)
                }
                if account.signedIn && account.skydiveAccessDenied && !account.busy &&
                    !live.active && reconnect == nil {
                    Link(
                        "查看 Skydive 使用条件",
                        destination: URL(string:"https://help.openai.com/en/articles/20001745-using-skydive-on-mac-and-windows")!
                    )
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight:44)
                }
                if let update = live.unreadUpdate {
                    Button(action:openLiveReply) {
                        Label(update.kind == .help ? "查看协助请求" : "查看最新回复",
                              systemImage:"envelope.badge.fill")
                    }.buttonStyle(.bordered).padding(.top,10)
                }
                if live.active && returnedFromSession && (!alwaysNotify || !live.bannersAvailable) {
                    Button("收不到通知？") { showNotifications = true }
                        .font(.subheadline).padding(.top,8)
                }
                if !account.code.isEmpty {
                    Text(account.code).font(.title2.monospaced().bold()).privacySensitive().padding(.vertical,14)
                    Button {
                        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier:account.code]],
                            options:[.localOnly:true,.expirationDate:Date().addingTimeInterval(120)])
                        copied = true
                        page = ApprovalPage(url:URL(string:"https://auth.openai.com/codex/device")!)
                    } label: {
                        Label("复制代码并打开 OpenAI",systemImage:"doc.on.doc")
                    }.buttonStyle(.borderedProminent)
                } else if account.busy || account.checkingAccess {
                    ProgressView().padding(.top,16)
                }
                if !live.active && !account.busy && reconnect == nil {
                    if homeIssue != nil {
                        if let detail = live.reconnectMessage {
                            Text(detail).font(.subheadline).foregroundStyle(.secondary).padding(.top, 14)
                        }
                        Text("重新连接不会共享屏幕或麦克风。")
                            .font(.footnote).foregroundStyle(ink.opacity(0.67))
                            .multilineTextAlignment(.center).padding(.top,16)
                    } else if !problem.isEmpty { Text(problem).foregroundStyle(.red).padding(.top,16) }
                    else if showVPNWarning {
                        VPNRecoveryActions(model:model, showCheckAgain: !prioritizeVPNCheck) {
                            model.clearVPNWarning()
                            model.localConnection.disconnect()
                            Task { await model.stop() }
                        }
                    }
                    else if !resumingSetup && !account.requiresAccessRecheck && !live.message.isEmpty && account.signedIn && !account.skydiveAccessDenied {
                        Text(live.message).font(.subheadline).foregroundStyle(.secondary).padding(.top,14)
                    }
                }
                Spacer(minLength:compact ? 16 : 40)
                if connectedBeforeSetup || resumingSetup {
                    Label("当前未共享屏幕和麦克风。",systemImage:"lock.fill")
                        .font(.footnote).foregroundStyle(ink.opacity(0.75)).padding(.bottom,20)
                }
                if live.speech.playing {
                    Button("停止朗读") { live.speech.interrupt() }.frame(minHeight:44)
                }
                if live.active {
                    if live.streaming && live.ownerPrompt == nil {
                        SpeakRepliesSwitch(speech: live.speech, audioReady: live.audioReady,
                                           setEnabled: live.setSpokenReplies)
                    }
                    if live.speech.enabled { ReplyVolumeWarning() }
                    sessionControls
                } else {
                    Button {
                        if prioritizeVPNCheck { model.checkVPNReachability() }
                        else if let reconnect {
                            SkyPhoneAnalytics.gate(.blocked, reason:.restoreCancelled)
                            startCancellation = startCancellation ?? .userCancelled
                            reconnect.cancel()
                        }
                        else if account.busy { login?.cancel() }
                        else { beginSharing(fromShortcut:false) }
                    } label: {
                        HStack(spacing:10) {
                            if account.showSessionHelp {
                                Image(systemName:"questionmark.circle").font(.title3.weight(.semibold))
                            } else if homeIssue != nil || prioritizeVPNCheck || account.skydiveAccessDenied {
                                Image(systemName:"arrow.clockwise").font(.title3.weight(.semibold))
                            } else if account.availability == .unavailable {
                                Image(systemName:"person.crop.circle").font(.title3.weight(.semibold))
                            } else if reconnect == nil && !account.busy && !account.needsAccessDecision && account.signedIn && canStart {
                                Image(systemName:"waveform").font(.title3.weight(.semibold))
                            }
                            Text(primaryTitle).font(.headline)
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal,20).padding(.vertical,15)
                        .frame(maxWidth:.infinity,minHeight:60)
                        .background {
                            Capsule().fill(LinearGradient(colors:[Color(red:0.07,green:0.42,blue:0.92),blue,Color(red:0.18,green:0.23,blue:0.78)],
                                startPoint:.topLeading,endPoint:.bottomTrailing))
                                .overlay(Capsule().strokeBorder(.white.opacity(0.24),lineWidth:1))
                                .shadow(color:blue.opacity(0.20),radius:14,y:7)
                        }
                        .contentShape(Capsule())
                    }.buttonStyle(.plain).frame(maxWidth:380)
                    .disabled(account.checkingAccess || needsInitialCheck || (prioritizeVPNCheck && model.checkingVPN))
                    if prioritizeVPNCheck {
                        Button("仍要尝试") { beginSharing(fromShortcut:false) }
                            .frame(minHeight:44)
                    } else if account.skydiveAccessDenied && !account.checkingAccess && !account.busy {
                        if account.showSessionHelp {
                            Button("重新检查权限") { Task { await recheckDeniedAccess() } }
                                .frame(minHeight:44)
                        }
                        Button("切换 ChatGPT 账号") {
                            SkyPhoneAnalytics.gate(.blocked, reason:.accessDenied)
                            confirmAccountSwitch = true
                        }.frame(minHeight:44)
                    } else if account.needsAccessDecision && !account.checkingAccess {
                        if account.availability == .unavailable {
                            Button("重新检查") { Task { await checkAccess(.retry) } }
                                .frame(minHeight:44)
                        } else if account.requiresAccessRecheck || account.accessFailure == .unauthorized {
                            Button("切换 ChatGPT 账号") { confirmAccountSwitch = true }
                                .frame(minHeight:44)
                        } else {
                            Button("跳过检查并继续") {
                                account.continueWithoutCheck()
                                if !canStart { setup = true }
                            }.frame(minHeight:44)
                        }
                    }
                }
                if !live.active && choosingLogin {
                    Button("改用代码登录") { startLogin(usingCode:true) }
                        .font(.subheadline).frame(minHeight:44).padding(.top,8)
                    if canStart {
                        Button("测试手机控制") { localTest = true }.frame(minHeight:44)
                    }
                } else if offerSessionTest {
                    Button("测试手机控制") { self.localTest = true }
                        .frame(minHeight:44)
                        .accessibilityIdentifier("session.testPhoneControl")
                } else if connectedBeforeSetup {
                    Button("使用其他账号") { confirmAccountSwitch = true }.frame(minHeight:44)
                }
                if live.streaming {
                    Label(live.speech.speakerMuted ? "正在共享屏幕 · 麦克风已暂停" : "正在向 OpenAI 共享屏幕和麦克风",systemImage:"dot.radiowaves.left.and.right")
                        .font(.caption).foregroundStyle(ink.opacity(0.75))
                        .frame(maxWidth:.infinity,alignment:.center).padding(.top,14)
                } else if homeIssue == nil && !live.active && account.signedIn && canStart && reconnect == nil && !account.skydiveAccessDenied && !account.needsAccessDecision {
                    if showAccessConfirmation && live.issue == nil && !showVPNWarning {
                        accessConfirmation.padding(.top,18).transition(.opacity)
                    } else if live.issue != nil || showVPNWarning {
                        Text(sharingDisclosure).font(.footnote).foregroundStyle(ink.opacity(0.67))
                            .multilineTextAlignment(.center).padding(.top,18)
                    }
                }
                Color.clear.frame(height:compact || readyToShare ? 12 : 30).accessibilityHidden(true)
            }.padding(.horizontal,24)
            if live.streaming {
                ScrollView { content.frame(minHeight:geo.size.height) }
                    .defaultScrollAnchor(.bottom).scrollBounceBehavior(.basedOnSize)
            } else if availableBuild != nil || offerSessionTest || choosingLogin || resumingSetup || connectedBeforeSetup || account.skydiveAccessDenied || account.needsAccessDecision || showVPNWarning || textSize.isAccessibilitySize || (UIDevice.current.userInterfaceIdiom == .pad && compact) {
                ScrollView { content.frame(minHeight:geo.size.height) }
                    .scrollBounceBehavior(.basedOnSize)
            } else {
                content.frame(maxWidth:.infinity,maxHeight:.infinity)
            }
        }
        .safeAreaInset(edge:.bottom,spacing:0) {
            if live.streaming && live.ownerPrompt == nil {
                OwnerComposer(live:live,composing:$composing)
            }
        }
        .task(id: phase == .active && problem == CellularStartup.restoreHint) {
            guard phase == .active, problem == CellularStartup.restoreHint else { return }
            for _ in 0..<5 {
                let path = await CellularStartup.Path.sample()
                guard !Task.isCancelled, phase == .active, problem == CellularStartup.restoreHint else { return }
                if path == .wifi || path == .cellular { problem = ""; return }
                do { try await Task.sleep(for:.seconds(1)) } catch { return }
            }
        }
        .onChange(of:live.streaming) { _, streaming in
            if !streaming { composing = false }
        }
        .coordinateSpace(name:"home")
        .onAppear {
            if HomeRouteTrace.enabled {
                model.localConnection.routeDiagnostic = { HomeRouteTrace.record($0) }
                traceHomeRoute("appear")
            }
        }
        .onChange(of:model.closing) { _, _ in traceHomeRoute("closingChanged") }
        .onChange(of:watchingHomeRoute) { _, watching in
            traceHomeRoute("eligibilityChanged")
            if !watching { model.localConnection.forgetRoute() }
        }
        .task(id:phase == .active && watchingHomeRoute) {
            traceHomeRoute("task")
            guard phase == .active, watchingHomeRoute,
                  await model.localConnection.observeReturningRoute() else { return }
            guard !Task.isCancelled, watchingHomeRoute, !model.backgrounded,
                  UIApplication.shared.applicationState == .active else {
                traceHomeRoute("suppressed")
                return
            }
            traceHomeRoute("warning")
            phoneIssue = .routeChanged
        }
        .task(id:account.availability) {
            guard account.availability == .available else {
                showAccessConfirmation = false
                return
            }
            withAnimation(reduceMotion ? nil : .spring(duration:0.3,bounce:0.18)) {
                showAccessConfirmation = true
            }
            AccessibilityNotification.Announcement("已确认 Skydive 权限").post()
            do { try await Task.sleep(for:.seconds(2)) } catch { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration:0.25)) {
                showAccessConfirmation = false
            }
        }
        .multilineTextAlignment(.center).foregroundStyle(ink).tint(blue)
        .background(LinearGradient(colors:[Color(red:0.88,green:0.94,blue:1),Color(red:0.98,green:0.99,blue:1)],startPoint:.top,endPoint:.bottom).ignoresSafeArea())
        .preferredColorScheme(.light)
        .accessibilityHidden(vpnChoice.presented || cellularStep != nil)
        .allowsHitTesting(!vpnChoice.presented && cellularStep == nil)
        .overlay {
            if let prompt = live.ownerPrompt {
                OwnerReview(live:live,prompt:prompt).id(prompt.id)
            } else if let cellularStep {
                CellularStartupView(step:cellularStep, working:reconnect != nil, message:cellularMessage,
                                    cancel:cancelCellularStartup, proceed:continueCellularStartup)
                    .task(id:cellularStep) {
                        // Do not hold a local screen session indefinitely if the
                        // owner walks away before turning data back on.
                        guard cellularStep == .resume else { return }
                        do { try await Task.sleep(for:.seconds(90)) } catch { return }
                        guard !Task.isCancelled, self.cellularStep == .resume else { return }
                        cancelCellularStartup()
                    }
            } else if vpnChoice.presented {
                NavigationStack {
                    VPNChoiceScreen(choice: vpnChoice, offerDownload: false)
                }
            }
        }
        .onChange(of: phase) { _, next in
            if next != .active {
                cellularPathRevision &+= 1
                model.endCellularRestart()
            }
            if next == .background {
                composing = false
                vpnChoice.resolve(.cancel)
                if cellularStep != nil { cancelCellularStartup() }
            }
        }
        .onDisappear {
            vpnChoice.resolve(.cancel)
            if cellularStep != nil { cancelCellularStartup() }
        }
        .sensoryFeedback(.impact(weight:.light,intensity:0.75),trigger:live.connected) { was, now in !was && now }
        .sensoryFeedback(.impact(weight:.medium,intensity:0.85),trigger:live.connected) { was, now in was && !now }
        .onOpenURL { url in
            if url == SkydiveAttributes.replyURL, live.ownerPrompt == nil { openLiveReply() }
        }
        .onChange(of:live.ownerPrompt?.id) { _, id in
            guard id != nil else { return }
            composing = false
            inbox.presented = false
            expandedReply = nil
            showNotifications = false
            settings = false
        }
        .onChange(of:live.active) { _, active in
            if !active {
                returnedFromSession = false
                if live.phoneDisconnected, account.signedIn {
                    phoneIssue = model.localConnection.status == .disconnected ? .routeChanged : .connection
                }
            }
        }
        .onChange(of:account.signedIn) { _, signedIn in
            if !signedIn {
                restoreFailed = false
                phoneIssue = nil
                inbox.presented = false
                inbox.clear()
                live.clearSessionMessage()
                model.endCellularRestart()
            }
        }
        .sheet(isPresented:$inbox.presented) { ReplyHistory(live:live,inbox:inbox) }
        .sheet(isPresented:$showSignInDetails) {
            NavigationStack {
                ScrollView {
                    VStack(alignment:.leading,spacing:18) {
                        Text("SkyPhone 是非官方应用。OpenAI 可能要求你授权 Codex 访问。")
                        Text("SkyPhone 会检查 Skydive 权限，并在钥匙串保存登录信息，直到你退出登录。")
                        Text("登录不会共享屏幕或打开麦克风。")
                    }.frame(maxWidth:.infinity,alignment:.leading).padding(24)
                }
                .navigationTitle("关于登录").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("完成") { showSignInDetails = false } }
            }.presentationBackground(Color(uiColor:.systemBackground))
            .presentationDetents([.medium,.large])
        }
        .sheet(item:$expandedReply) { reply in
            NavigationStack {
                ScrollView {
                    Text(verbatim:reply.text).privacySensitive().multilineTextAlignment(.leading)
                        .frame(maxWidth:.infinity,alignment:.leading).padding()
                }.navigationTitle("SkyPhone").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("完成") { expandedReply = nil } }
                    .safeAreaInset(edge:.bottom) {
                        if live.active {
                            Button("结束会话") {
                                live.stop()
                                expandedReply = nil
                            }.padding()
                        }
                    }
            }.presentationDetents([.medium,.large])
        }
        .sheet(isPresented:$showNotifications) {
            NavigationStack {
                SessionNotifications()
                    .toolbar { Button("完成") { showNotifications = false } }
            }.presentationDetents([.medium,.large])
        }
        .sheet(isPresented: $initialVoice) {
            NavigationStack {
                VoiceSettings(speech: live.speech)
                    .toolbar { Button("完成") { initialVoice = false } }
            }.presentationDetents([.large])
        }
        .sheet(isPresented:$settings) {
            SkydiveSettings(updateStatus: updateStatus, model: model, account: account, live: live)
                .onDisappear { if !account.signedIn { problem = "" } }
        }
        .sheet(isPresented:$localTest) { PhoneTapCheck(model:model) }
        .onChange(of:model.phoneReady) { _, ready in
            if ready { phoneIssue = nil }
        }
        .sheet(isPresented:$setup,onDismiss:{
            finishingSetup = false
            reconnectOnOpen = false
            if model.phoneReady || recovery != .none { phoneIssue = nil }
        }) {
            NavigationStack {
                if finishingSetup {
                    NotificationSetup { setup = false }
                } else {
                    PhoneSetup(model:model,continueToNotifications:account.signedIn ? { finishingSetup = true } : nil, reconnectOnOpen:reconnectOnOpen, onConnectionVerified:live.clearSharingTimeout)
                }
            }
        }
        .onChange(of:account.browserURL) { _, url in
            page = url.map { ApprovalPage(url:$0) }
        }
        .onChange(of:account.busy) { _, busy in
            if !busy { page = nil }
        }
        .sheet(item:$page,onDismiss:{
            if account.browserURL != nil { login?.cancel() }
        }) { browser in
            ApprovalBrowser(url:browser.url).ignoresSafeArea()
        }
        .alert("切换 ChatGPT 账号？",isPresented:$confirmAccountSwitch) {
            Button("退出登录",role:.destructive) {
                do {
                    try account.logout()
                    shortcutConsent = false
                    problem = ""
                } catch {
                    problem = error.localizedDescription
                }
            }
            Button("取消",role:.cancel) {}
        } message: {
            Text("请先退出，再连接有 Skydive 权限的 ChatGPT 账号。")
        }
        .sheet(isPresented:$explainNotifications) {
            NavigationStack {
                NotificationSetup {
                    explainNotifications = false
                    resumeAfterNotifications = true
                }
            }
        }
        .alert("允许通过「启动 SkyPhone」快捷指令共享？",isPresented:$share) {
            Button("开始聆听") { SkyPhoneAnalytics.gate(.consent); shortcutConsent = true; startSession() }
            Button("取消",role:.cancel) { SkyPhoneAnalytics.gate(.blocked, reason:.sharingCancelled) }
        } message: {
            Text("每次运行快捷指令都会请求屏幕共享许可。批准后，你的麦克风声音和整个屏幕（包括可见通知）都会共享给 OpenAI，直到你暂停或停止。")
        }
        .onChange(of:SkydiveLaunch.shared.pending,initial:true) { _,_ in handleShortcut() }
        .onChange(of:phase,initial:true) { _, phase in
            if phase == .active {
                live.returnedToApp()
                SkyPhoneAnalytics.recordAppOpened()
                account.restoreIfNeeded()
                if needsInitialCheck && !account.checkingAccess {
                    Task {
                        guard needsInitialCheck else { return }
                        await checkAccess(.restored)
                    }
                }
            }
        }
        // SwiftUI may publish .inactive after the process has already
        // backgrounded. Request at UIKit's earlier edge when possible.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            if model.pairing { model.prepareForSettings() }
        }
        .onChange(of:phase) { _, phase in
            traceHomeRoute("phase")
            if phase == .background {
                resumeAfterNotifications = false
                if watchingHomeRoute {
                    model.localConnection.rememberRoute()
                }
                returnedFromSession = live.streaming
                if reconnect != nil && startCancellation == nil {
                    startCancellation = .backgrounded
                    if cellularStep == nil && !live.active && problem.isEmpty && recovery == .none {
                        problem = "启动中断。保持 SkyPhone 打开，再点「开始共享」。"
                    }
                }
                reconnect?.cancel()
                live.background(true)
            }
            if phase == .active {
                account.restoreIfNeeded()
                if model.chatGPTUnreachable { model.checkVPNReachability() }
            }
            if phase == .inactive && model.pairing {
                model.prepareForSettings()
            } else {
                model.sceneChanged(isBackground:phase == .background, streamingAudio:live.streaming)
            }
            if phase == .active { handleShortcut() }
        }
        // iOS can return the permission result before the scene becomes active.
        .onChange(of:resumeAfterNotifications && phase == .active) { _, ready in
            guard ready else { return }
            resumeAfterNotifications = false
            startSession(checkNotifications:false)
        }
    }
}

private struct SkydiveSettings: View {
    let updateStatus: TestFlightUpdate.Status?
    let model: ProbeModel
    let account: GlideAccount
    let live: GlideLive
    @Environment(\.dismiss) private var dismiss
    @AppStorage("skydive.shareConsent.v2") private var shortcutConsent = false
    @State private var confirmSignOut = false
    @State private var enteringReviewCode = false
    @State private var incorrectReviewCode = false
    @State private var reviewCode = ""
    private let configuredReviewCode = Bundle.main.object(forInfoDictionaryKey: "SkyPhoneReviewCode") as? String ?? ""

    @State private var logoutError = false
    @State private var destination: Destination?
    @AppStorage("glide.connectedOnce") private var returning = false

    @ViewBuilder private var buildStatus: some View {
        switch updateStatus {
        case .latest:
            HStack(spacing: 4) {
                Image(systemName: "checkmark").font(.caption2.bold())
                Text("已是最新版本")
            }
            .foregroundStyle(.secondary)
        case .update:
            HStack(spacing: 4) {
                Text("更新")
                Image(systemName: "arrow.up.right").font(.caption2.bold())
            }
            .foregroundStyle(Color.accentColor)
        case nil:
            EmptyView()
        }
    }

    private enum Destination: String, Identifiable {
        case phone, usage, reviewerDemo, tapCheck, guide
        var id: String { rawValue }
    }

    private func settingLabel(_ title: String, icon: String, color: Color, disclosure: Bool = false) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(color.gradient, in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            Text(title).foregroundStyle(.primary)
            Spacer(minLength: 0)
            if disclosure {
                Image(systemName: "chevron.right")
                    .font(.footnote.bold())
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    var body: some View {
        NavigationStack {
            Form {
                if live.streaming {
                    Section {
                        Label("正在向 OpenAI 共享屏幕和麦克风",systemImage:"dot.radiowaves.left.and.right")
                    }
                }
                Section {
                    Button { destination = .phone } label: {
                        settingLabel("手机控制", icon: "iphone", color: .blue, disclosure: true)
                    }
                    .buttonStyle(.plain)
                    .disabled(live.active || account.skydiveAccessDenied || account.needsAccessDecision ||
                              account.needsInitialCheck(returning:returning))
                    Button { destination = .guide } label: {
                        settingLabel("如何共享屏幕", icon: "rectangle.on.rectangle", color: .blue, disclosure: true)
                    }.buttonStyle(.plain)
                    NavigationLink {
                        Form {
                            Section("设置操作按钮") {
                                Text("1. 打开 iPhone 的「设置」，选择「操作按钮」。")
                                Text("2. 滑到「快捷指令」，点「选取快捷指令」。")
                                Text("3. 搜索并选择「启动 SkyPhone」。")
                            }
                            Section {
                                Text("长按操作按钮可打开 SkyPhone。若有提示，请先解锁 iPhone。")
                                Text("设置后将开始向 OpenAI 共享屏幕和麦克风。首次运行快捷指令时需要确认。")
                            }
                        }.navigationTitle("操作按钮")
                    } label: {
                        settingLabel("操作按钮", icon: "button.vertical.left.press", color: .indigo)
                    }
                    Button { destination = .usage } label: {
                        settingLabel("用量与历史", icon: "chart.bar.fill", color: .teal, disclosure: true)
                    }
                    .buttonStyle(.plain)
                } header: {
                    Text("通用")
                } footer: {
                    if live.active {
                        Text("请先结束会话，再设置手机控制、测试设备或退出登录。")
                    }
                }
                Section {
                    NavigationLink { VoiceSettings(speech: live.speech) } label: {
                        settingLabel("语音回复", icon: "speaker.wave.2.fill", color: .indigo)
                    }.disabled(live.active)
                    NavigationLink { SessionNotifications() } label: {
                        settingLabel("通知", icon: "bell.fill", color: .red)
                    }
                    NavigationLink { MicrophoneCheck() } label: {
                        settingLabel("测试麦克风", icon: "mic.fill", color: .pink)
                    }
                    .disabled(live.active)
                    Button { destination = .tapCheck } label: {
                        settingLabel("测试手机控制", icon: "iphone.gen3.radiowaves.left.and.right", color: .blue, disclosure: true)
                    }
                    .buttonStyle(.plain)
                    .disabled(live.active)
                } header: {
                    Text("设备检查")
                } footer: {
                    Text("通过本机 VPN 在 SkyPhone 内测试截屏和一次点击，不会启动 ChatGPT 会话。")
                }
                Section("剪贴板") {
                    Text("粘贴长文本或表情符号时，SkyPhone 会在本机短暂保存剪贴板内容。如果你没复制新内容，应用会尝试还原。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("高级") {
                    NavigationLink {
                        TrojanSettings {
                            if model.chatGPTUnreachable { model.checkVPNReachability() }
                            if account.signedIn && account.needsAccessDecision {
                                Task { _ = await account.checkAccess() }
                            }
                        }
                    } label: {
                        settingLabel("自动代理", icon: "network", color: .teal)
                    }
                    .disabled(live.active || account.busy || account.checkingAccess)
                }
                if account.signedIn {
                    if shortcutConsent {
                        Section {
                            Button("下次使用快捷指令时询问") { shortcutConsent = false }
                        } footer: {
                            Text("此设置只影响「启动 SkyPhone」快捷指令。每次共享屏幕仍需你批准。")
                        }
                    }
                    Section {
                        Button("退出登录",role:.destructive) { confirmSignOut = true }
                            .disabled(live.active)
                    }
                }
                if !configuredReviewCode.isEmpty && !account.signedIn {
                    Section("帮助") {
                        Button("输入审核码") {
                            reviewCode = ""
                            enteringReviewCode = true
                        }
                    }
                }
                Section {
                    Link(destination: SetupJourney.troubleshootingGuide) {
                        settingLabel("故障排查", icon: "questionmark.circle.fill", color: .blue)
                    }
                    if let endpoint = SendFeedback.endpoint {
                        NavigationLink {
                            SendFeedback(endpoint: endpoint, pairingSummary: model.pairingSummary)
                        } label: {
                            settingLabel("发送反馈", icon: "bubble.left.fill", color: .indigo)
                        }
                    }
                }
                Section {
                    let version = Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "—"
                    let build = Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? "—"
                    VStack(spacing: 5) {
                        Link(destination: URL(string: "https://skyphone.anandxyz.chatgpt.site/")!) {
                            HStack(spacing: 6) {
                                Image("SkydiveMark").resizable().frame(width: 18, height: 18)
                                Text("SkyPhone 中文版").fontWeight(.semibold)
                                Image(systemName: "arrow.up.right").font(.caption2.bold())
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("SkyPhone 网站")
                        Text("版本 \(version) · 构建 \(build) · 简体中文")
                        Text("供个人使用的非官方汉化版。")
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }
            }
            .scrollContentBackground(.hidden)
            .background {
                LinearGradient(colors: [.blue.opacity(0.11), .clear], startPoint: .top, endPoint: .center)
                    .background(Color(uiColor: .systemGroupedBackground))
                    .ignoresSafeArea()
            }
            .navigationTitle("设置")
            .toolbar { Button("完成") { dismiss() } }
            .sheet(item:$destination) { item in
                switch item {
                case .phone: NavigationStack { PhoneSetup(model:model, onConnectionVerified:live.clearSharingTimeout) }
                case .usage: RunDetails(diagnostics:live.diagnostics,account:account)
                case .reviewerDemo: ReviewerDemo(model:model)
                case .tapCheck: PhoneTapCheck(model: model)
                case .guide: SharingGuide()
                }
            }
            .alert("输入审核码",isPresented:$enteringReviewCode) {
                SecureField("审核码",text:$reviewCode)
                    .keyboardType(.asciiCapable)
                Button("打开演示") {
                    if reviewCode.trimmingCharacters(in:.whitespacesAndNewlines) == configuredReviewCode {
                        destination = .reviewerDemo
                    } else {
                        incorrectReviewCode = true
                    }
                    reviewCode = ""
                }
                Button("取消",role:.cancel) { reviewCode = "" }
            }
            .alert("审核码错误",isPresented:$incorrectReviewCode) {
                Button("好",role:.cancel) {}
            }
            .confirmationDialog("退出 SkyPhone？",isPresented:$confirmSignOut,titleVisibility:.visible) {
                Button("退出登录",role:.destructive) {
                    do { try account.logout(); shortcutConsent = false; dismiss() }
                    catch { logoutError = true }
                }
            }
            .alert("无法退出登录",isPresented:$logoutError) {
                Button("好",role:.cancel) {}
            } message: { Text("请解锁 iPhone 后重试。") }
        }
        .multilineTextAlignment(.leading)
    }
}

private struct RunDetails: View {
    let diagnostics: GlideDiagnostics
    let account: GlideAccount
    @State private var usage: AccountUsage?
    @State private var loading = true
    @State private var measuring = true
    @State private var history: [GlideReport] = []
    @State private var selected = 0
    @State private var confirmDelete = false

    private func label(_ index: Int) -> String {
        let stamp = history[index].startedAt?.formatted(date:.abbreviated,time:.standard) ?? "以往会话"
        return index == 0 ? "最近一次 · " + stamp : stamp
    }
    @Environment(\.dismiss) private var dismiss
    @State private var failed = false

    var body: some View {
        NavigationStack {
            List {
                if account.signedIn {
                    Section("账号用量") {
                        if let usage {
                            ForEach(usage.windows.indices,id:\.self) { i in
                                let window = usage.windows[i]
                                VStack(alignment:.leading,spacing:5) {
                                    LabeledContent(window.label,value:"剩余 " + window.remaining)
                                    ProgressView(value:100-window.used_percent,total:100)
                                    Text("重置时间 " + Date(timeIntervalSince1970:Double(window.reset_at)).formatted(date:.abbreviated,time:.shortened))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        } else if loading { ProgressView() }
                        else { Text("无法查看账号限额，请下拉重试。") }
                    }
                }
                if history.indices.contains(selected) {
                    let run = history[selected]
                    Section("会话历史") {
                        Picker("会话",selection:$selected) {
                            ForEach(history.indices,id:\.self) { i in Text(label(i)).tag(i) }
                        }.pickerStyle(.navigationLink)
                        if let build = run.build { LabeledContent("构建版本",value:build) }
                        LabeledContent("已执行操作",value:String(run.accepted))
                        LabeledContent("已拒绝指令",value:String(run.declined))
                        let helps = run.actions.filter { $0.notice == .help }
                        if let last = helps.last {
                            let resumed = run.actions.contains { $0.atMs > last.atMs && $0.result == .accepted }
                            LabeledContent("协助提示",value:String(helps.count))
                            LabeledContent("协助后的输入",value:resumed ? "是" : "无")
                        }
                        if let last = run.performance?.lastInputMs {
                            LabeledContent("距上次输入",value:String(format:"%.1f 秒",Double(max(0,run.durationMs-last))/1000))
                        }
                        if let timeouts = run.performance?.navigationTimeouts {
                            LabeledContent("画面更新超时",value:String(timeouts))
                        }
                    }

                    Section {
                        LabeledContent("共享时长",value:"\(run.sharingMs/1000) 秒")
                        if let changes = run.usageChange, !changes.isEmpty {
                            ForEach(changes.indices,id:\.self) { i in
                                let change = changes[i]
                                let label = change.seconds == 604800 ? "每周" : "\(change.seconds/3600) 小时"
                                LabeledContent(label,value:change.points == 0 ? "无明显变化" : String(format:"已用 %.2f%%",change.points))
                            }
                        } else if measuring && selected == 0 { Text("正在检查用量变化…").foregroundStyle(.secondary) }
                        else { Text("暂无可比较的用量数据。").foregroundStyle(.secondary) }
                    } header: { Text("估计用量") }
                    footer: { Text("根据会话期间的账号变化估算。其他会话、四舍五入和更新延迟都可能影响结果。") }

                    if let perf = run.performance {
                        Section {
                            if let span = perf.inputSpanMs {
                                LabeledContent("首次至末次输入",value:String(format:"%.2f 秒",Double(span)/1000))
                            }
                            if let frames = perf.navigationFrames, frames > 0 {
                                LabeledContent("导航后画面更新",value:"平均 \((perf.navigationDelayMs ?? 0)/frames) 毫秒")
                            }
                            if let packets = perf.audioPackets {
                                LabeledContent("已发音频包",value:String(packets))
                                LabeledContent("已发视频包",value:String(perf.videoPackets ?? 0))
                                if let signal = perf.signalDetected {
                                    LabeledContent("WebRTC 信号",value:signal ? "检测到声音" : "静音")
                                }
                                if let signal = perf.microphoneSignal {
                                    LabeledContent("麦克风信号",value:signal ? "检测到声音" : "静音")
                                }
                                if let count = perf.audioRestarts {
                                    LabeledContent("麦克风重试次数",value:String(count))
                                }
                            }
                            if let taps = perf.tapFrames, taps > 0 {
                                LabeledContent("点击后画面更新",value:"平均 \((perf.tapDelayMs ?? 0)/taps) 毫秒")
                            }
                            if let moving = perf.movingFrames {
                                LabeledContent("暂缓的动态画面",value:String(moving))
                            }
                            if let hits = perf.settleLimitHits {
                                LabeledContent("滚动等待达 2 秒",value:String(hits))
                            }
                            LabeledContent("已拦截过期指令",value:String(run.actions.filter { $0.result == .oldView }.count))
                            LabeledContent("指令批次",value:String(perf.batches))
                            LabeledContent("等待画面",value:"\(perf.frameWaitMs) 毫秒")
                            LabeledContent("等待指令",value:String(format:"%.2f 秒",Double(perf.sleepMs)/1000))
                            LabeledContent("平均每帧处理时间",value:"\(perf.renderMs/max(1,perf.rendered)) 毫秒")
                            LabeledContent("已跳过重复帧",value:String(perf.skipped))
                        } header: { Text("性能") }
                        footer: { Text("画面处理包括缩放和查重。输入计时不含启动和最后的语音回复。") }
                    }
                    Section("会话详情") {
                        LabeledContent("结束原因",value:run.end.map { ReportText.label($0.rawValue) } ?? "报告不完整")
                        if let code = run.serviceCode {
                            LabeledContent("服务错误",value:code)
                            if let matched = run.errorReferencesLastReply {
                                LabeledContent("错误涉及上一条回复",value:matched ? "是" : "否")
                            }
                            if let ms = run.errorAfterReplyMs {
                                LabeledContent(ms < 0 ? "回复前出错" : "回复后出错",value:"\(abs(ms)) 毫秒")
                            }
                            if let ms = run.errorQueueMs { LabeledContent("错误排队时间",value:"\(ms) 毫秒") }
                        }
                        LabeledContent("时长",value:"\(run.durationMs/1000) 秒")
                        if let ms = run.phoneSetupMs { LabeledContent("手机设置",value:"\(ms) 毫秒") }
                        if let ms = run.firstSoundMs { LabeledContent("启动至首次收音",value:"\(ms) 毫秒") }
                        if let ms = run.connectionMs { LabeledContent("实时连接",value:"\(ms) 毫秒") }
                        LabeledContent("音频中断",value:String(run.interruptions))
                        LabeledContent("屏幕帧率",value:String(format:"%.1f",run.fps))
                        LabeledContent("平均画面延迟",value:"\(run.meanFrameAgeMs) 毫秒")
                        LabeledContent("控制停顿",value:String(run.stalls))
                    }
                    Section("时间线 · 从新到旧") {
                        if run.omitted > 0 { Text("已省略此前 \(run.omitted) 条事件") }
                        ForEach(run.actions.indices.reversed(),id:\.self) { i in
                            let action = run.actions[i]
                            RunEventRow(action:action)
                        }
                    }
                    Section {
                        Button("删除历史",role:.destructive) { confirmDelete = true }
                            .confirmationDialog("删除本机所有会话报告？",isPresented:$confirmDelete,titleVisibility:.visible) {
                                Button("删除所有报告",role:.destructive) {
                                    do { try diagnostics.delete(); dismiss() } catch { failed = true }
                                }
                            }
                        if failed { Text("无法删除报告。") }
                    } footer: {
                        Text("最近 20 次会话报告保存在本机。仅记录时间和操作类别，不包含截图、音频、输入内容或回复。")
                    }
                } else {
                    Text("暂无报告。下次实时会话的报告会保存在这里。")
                }
            }
            .navigationTitle("用量与历史")
            .task {
                history = diagnostics.history()
                usage = await account.usage()
                loading = false
                await diagnostics.waitForUsage()
                history = diagnostics.history()
                measuring = false
            }
            .refreshable { usage = await account.usage() }
            .toolbar { Button("完成") { dismiss() } }
        }
    }
}

private struct RunEventRow: View {
    let action: GlideReport.Action
    var body: some View {
        VStack(alignment:.leading,spacing:4) {
            HStack {
                Text(ReportText.label(action.notice?.rawValue ?? action.kind.rawValue))
                    .font(.subheadline.weight(.medium))
                if let scroll = action.scroll { Text(ReportText.label(scroll.rawValue)).font(.caption) }
                Spacer()
                Text(String(format:"%.2f 秒",Double(action.atMs)/1000)).monospacedDigit()
            }
            if action.notice == nil {
                Text("\(ReportText.label(action.resultLabel)) · \(action.durationMs) 毫秒")
                if let link = action.link { Text(link.label) }
                if let pickup = action.pickupMs, let service = action.serviceMs {
                    Text("等待接收 \(pickup) 毫秒 · 应用服务 \(service) 毫秒")
                }
                if let ms = action.screenMs { Text("画面在 \(ms) 毫秒后更新") }
                if action.timedOut == true { Text("画面更新超时").foregroundStyle(.orange) }
                if let delay = action.queueMs, delay > 0 { Text("排队 \(delay) 毫秒") }
            }
        }.font(.caption).foregroundStyle(.secondary)
    }
}

private extension DiscoveryIssue {
    var phoneTestGuidance: String {
        switch self {
        case .verificationFailed:
            "已发现 iPhone，但无法验证连接。请连接 Wi-Fi，保持解锁并点「运行测试」。"
        case .verificationRejected:
            "iPhone 拒绝了已保存的配对。请在设置的「手机控制」中重新配对。"
        case .noResponse:
            "iPhone 未响应，请检查 Wi-Fi 和开发者模式，再点「运行测试」。"
        case .localNetworkDenied:
            "在设置中允许 SkyPhone 使用本地网络，再点「运行测试」。"
        case .browserStopped, .vpnDisconnected:
            guidance
        }
    }
}

private struct PhoneTapCheck: View {
    @State private var vpnChoice = VPNChoice(.tap)
    @AppStorage(PhoneSetupRecovery.key) private var recovery = PhoneSetupRecovery.none
    @AppStorage("glide.lastPhone") private var lastPhone: String?
    let model: ProbeModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var target = ProbeTargetControl()
    @State private var running = false
    @State private var passed = false
    @State private var status = ""
    @State private var interrupted = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    ProbeTargetButton(control: target, activated: passed, usesBloom: true) {
                        if running { model.testTargetActivated() }
                    }
                    .frame(width: 148, height: 148)
                    .overlay(alignment: .bottomTrailing) {
                        if passed {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 42))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, .green)
                                .transition(.scale.combined(with: .opacity))
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .animation(reduceMotion ? nil : .spring(duration: 0.4, bounce: 0.3), value: passed)
                    VStack(spacing: 8) {
                        Text(passed ? "测试通过" : "检查屏幕与触控")
                            .font(.title.bold())
                        if !passed && (running || status.isEmpty) {
                            Text(running ? "SkyPhone 会自动读取代码，无需输入。"
                                         : "保持 iPhone 竖直，SkyPhone 会自动点击图标一次，请勿手动点击。")
                                .foregroundStyle(.secondary)
                        }
                    }
                    // Keep the challenge legible for screen verification.
                    if running && !passed {
                        Text(model.challenge)
                            .font(.system(size: 30, weight: .bold, design: .monospaced))
                            .lineLimit(1).minimumScaleFactor(0.5)
                            .padding(.vertical, 12).padding(.horizontal, 14)
                            .background(.background, in: RoundedRectangle(cornerRadius: 16))
                    }
                    if !status.isEmpty {
                        Text(status).accessibilityIdentifier("settings.tapResult")
                    }
                }
                .padding(24)
                .padding(.top, 36)
                .multilineTextAlignment(.center)
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 12) {
                    Text("截屏仅保留在本机。本测试使用本机 VPN，不会启动 ChatGPT。")
                        .foregroundStyle(.secondary).font(.footnote)
                    Button {
                        passed = false
                        interrupted = false
                        running = true
                    } label: {
                        Text(running ? "测试中…" : (passed ? "重新测试" : "运行测试"))
                            .font(.headline).frame(maxWidth: .infinity, minHeight: 56)
                            .foregroundStyle(.white)
                            .background(Color(red: 0.14, green: 0.35, blue: 0.88), in: RoundedRectangle(cornerRadius: 20))
                    }
                    .opacity(running || phase != .active ? 0.6 : 1)
                    .disabled(running || phase != .active)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
                .multilineTextAlignment(.center)
                .background(Color(uiColor: .systemBackground))
            }
            .background(LinearGradient(colors: [.cyan.opacity(0.12), .blue.opacity(0.06), .clear],
                                        startPoint: .top, endPoint: .bottom).ignoresSafeArea())
            .navigationTitle("测试手机控制")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { dismiss() }.disabled(running) }
            .inlineVPNChoice(vpnChoice)
        }
        .interactiveDismissDisabled(running)
        .onChange(of: phase) { _, next in
            if running && next != .active {
                interrupted = true
                model.cancelSelfTap()
            }
        }
        .onDisappear { if running { model.cancelSelfTap() } }
        .task(id: running) {
            if running { await check() }
        }
    }

    private func check() async {
        enum TapCheckError: Error { case noFrame }
        defer { running = false }
        guard !model.testing, !model.pairing, !model.closing, model.agentRun?.active != true else {
            status = "请先结束当前会话再测试。"
            return
        }
        SkyPhoneAnalytics.tapCheck("started")
        defer { SkyPhoneAnalytics.tapCheck(passed ? "verified" : (interrupted ? "interrupted" : "failed")) }
        let verificationPhone = recovery == .verification ? lastPhone : nil
        let previousStart = model.localConnection.manualStartGeneration
        status = "正在连接此 iPhone…"
        do {
            try await model.restorePhone(confirmSwitch:vpnChoice.confirm)
            try Task.checkCancellation()
            // Only retry a missing marker, which fails before input submission.
            // A newly delivered frame can still contain the previous sheet.
            let testedSession = model.session?.id
            let challenge = model.challenge
            let deadline = ContinuousClock.now.advanced(by: .seconds(6))
            for attempt in 0..<3 {
                let start = Date()
                for _ in 0..<40 {
                    if interrupted || ContinuousClock.now >= deadline ||
                        (model.latestFrame?.metadata.receivedAt ?? .distantPast) > start { break }
                    try await Task.sleep(for: .milliseconds(50))
                }
                guard !interrupted, phase == .active, !Task.isCancelled,
                      model.challenge == challenge else { throw CancellationError() }
                guard ContinuousClock.now < deadline,
                      let received = model.latestFrame?.metadata.receivedAt, received > start else {
                    throw TapCheckError.noFrame
                }
                status = "正在检查屏幕与触控…"
                model.runSelfTap(target: target)
                while model.testing && !interrupted && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(50))
                }
                guard !interrupted, !Task.isCancelled else { throw CancellationError() }
                guard !model.testing, !model.selfTapPassed, attempt < 2,
                      model.lastSelfTapBlocker == "markerNotFound" else { break }
            }
            if model.testing {
                status = "检查超时，未能确认点击。"
            } else if model.selfTapPassed {
                // A voluntary test can resolve the same phone's failed verification.
                // Never dismiss a newer pairing or VPN request.
                if recovery == .verification, let verificationPhone, lastPhone == verificationPhone,
                   let testedSession, model.session?.id == testedSession,
                   model.session?.device.id.rawValue == verificationPhone,
                   model.challenge == challenge, phase == .active, !model.closing {
                    recovery = .none
                }
                passed = true
                status = "已验证 SkyPhone 内的屏幕与触控，尚未测试其他应用。"
            } else if model.lastSelfTapBlocker == "markerNotFound" {
                status = "无法读取测试代码，尚未点击。请重试。"
            } else {
                status = model.lastSelfTapBlocker == nil ? "无法确认点击，请重试。" : model.message
            }
        } catch is CancellationError {
            status = "检查中断。请保持 SkyPhone 打开并重试。"
        } catch TapCheckError.noFrame {
            status = "未收到新画面，请保持 SkyPhone 打开并重试。"
        } catch let issue as DiscoveryIssue {
            status = issue.phoneTestGuidance
        } catch {
            status = "无法连接。请检查手机控制后重试。"
        }
        model.cancelSelfTap()
        if !model.closing { await model.stop() }
        // A successful tap hands a working route to Start sharing. Never
        // tear down a reused route or a profile restored on cold launch.
        if !passed && model.localConnection.manualStartGeneration != previousStart {
            model.clearVPNWarning()
            model.localConnection.disconnect()
        }
    }
}
