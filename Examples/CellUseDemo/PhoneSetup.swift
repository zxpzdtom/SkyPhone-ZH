// SkyPhone 中文版：修改界面文字与本机提示。
import DeviceHubMedia
import SwiftUI
import DeviceHubClient
import DeviceHubCore
import NetworkExtension
import Network
import UIKit
import UserNotifications

// The last failed setup step belongs to the phone. Keep connectedOnce for
// account checks, analytics and the saved pairing. A test tap is optional.
enum PhoneSetupRecovery: String {
    static let key = "glide.phoneSetupRecovery"
    case none, vpn, verification, pairAgain

    init?(issue: DiscoveryIssue) {
        switch issue {
        case .vpnDisconnected: self = .vpn
        case .verificationFailed: self = .verification
        case .verificationRejected: self = .pairAgain
        case .localNetworkDenied, .noResponse, .browserStopped: return nil
        }
    }

    var guidance: String {
        switch self {
        case .none: ""
        case .vpn: "控制手机需要本地连接。请继续设置以查看 VPN 请求。"
        case .verification: "已发现此 iPhone，但无法验证连接。请连接 Wi-Fi 并保持解锁，然后用已保存的配对重试。"
        case .pairAgain: "此 iPhone 拒绝了已保存的配对。请在开发者模式中重新配对。"
        }
    }
}

private struct PreparationDetails: View {
    @Environment(\.dismiss) private var dismiss
    let checkAgain: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:16) {
                    Text("SkyPhone 会先检查 Apple 开发者映像，如有需要会从 GitHub 或 jsDelivr 下载并验证约 21 MB 的文件。")
                    Text("SkyPhone 会将设备标识发送给 Apple 以获取签名。若已注册的旧映像不再挂载，将予以替换。")
                    DownloadConnectionCheck()
                    Button("检查此 iPhone 上已有的文件", action:checkAgain)
                        .frame(minHeight:44)
                }.padding(24)
            }
            .navigationTitle("关于设备准备")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(Color(uiColor: .systemBackground))
    }
}

struct PhoneSetup: View {
    @Bindable var model: ProbeModel
    @State private var vpnChoice = VPNChoice(.setup)
    var continueToNotifications: (() -> Void)? = nil
    var reconnectOnOpen = false
    var onConnectionVerified: (() -> Void)? = nil
    @State private var startedReconnect = false
    @State private var offerNotifications = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("glide.connectedOnce") private var returning = false
    @AppStorage(PhoneSetupRecovery.key) private var recovery = PhoneSetupRecovery.none
    @State private var journey = SetupJourney(emit: SkyPhoneAnalytics.setup)
    @Environment(\.scenePhase) private var phase
    @State private var stage: Stage = .welcome
    @State private var work: Task<Void,Never>?
    @State private var cellularTarget: DeviceSummary?
    @State private var retryHint = RouteObservation.Hint.original
    private var watchingRetry: Bool { phase == .active && stage == .failed && cellularTarget != nil }
    private var waitingForRoute: Bool {
        retryHint == .checking || retryHint == .waiting || (retryHint == .original && wifi.path == .available)
    }
    @State private var restoreData = false
    @State private var missingImage: DeviceSummary?
    @State private var preparingImage = false
    @State private var showPreparationDetails = false
    @State private var showingFeedback = false
    @State private var connectionSource: SetupJourney.ConnectionSource?
    @State private var phoneCheck: PhoneCheck?
    @State private var preparationStep: PreparationStep?
    @State private var issue = ""
    @State private var showSavedWiFiHint = false
    @State private var openSettings = false
    @State private var retryPair = false
    private enum DiscoveryStatus {
        case checking, visibleLocally, unavailable, notVisible, denied, stopped

        var message: String {
            switch self {
            case .checking: "正在检查本地网络…"
            case .visibleLocally: "已能在本地网络中发现 SkyPhone，请到设置中检查开发者模式。"
            case .unavailable: "无法开始查找设备。请检查 Wi-Fi 和本地网络权限后重试。"
            case .notVisible: "未找到配对服务。请检查 Wi-Fi 和本地网络权限后重试。"
            case .denied: "本地网络权限已关闭。请在 SkyPhone 的系统设置中开启「本地网络」，返回后重试。"
            case .stopped: "查找已停止。如果仍看不到开发者模式，请重试。"
            }
        }
    }
    @State private var discoveryStatus: DiscoveryStatus = .checking
    @State private var retriedDiscovery = false
    @State private var helpExpanded = false
    @State private var returningFromNetworkSettings = false
    @State private var needsPairingRetry = false
    @State private var wifi = SetupJourney.WiFiRecovery()
    @State private var handoff = SetupJourney.Handoff()
    @State private var nearbyHosts: NWBrowser?
    @State private var showModeHelp = false
    // Only the user can confirm the switch. A Bonjour result is not that confirmation.
    @State private var completedModeStep = false
    @State private var modeDisabled = false
    @State private var tools = false

    enum Stage {
        case welcome, starting, reveal, preparingPairing, pair, pairing, expired, choose, finding, ready, failed
        var progress: Int {
            switch self {
            case .welcome, .starting: 1
            case .reveal, .preparingPairing: 2
            default: 3
            }
        }
    }

    private var waitingForPeer: Bool {
        guard stage == .pairing, model.pairing, model.advertising,
              let attempt = model.pairingAttempt else { return false }
        return attempt.phase == .awaitingApproval && attempt.failure == nil && !attempt.expired()
    }

    private func recordHandoff(_ phase: ScenePhase) {
        if phase == .background {
            if let event = handoff.leave(waitingForPeer: waitingForPeer, starting: stage == .pairing && (!model.pairing || !model.advertising)) {
                journey.record(.handoff(event))
            }
            journey.record(.background)
        } else if phase == .active {
            journey.record(.resumed)
            let attempt = model.pairingAttempt
            let reachedPeer = attempt?.phase == .peerConnected || attempt?.phase == .saving ||
                attempt?.phase == .saved || attempt?.phase == .ready
            let expired = attempt?.failure == .backgroundDenied || attempt?.failure == .backgroundExpired || attempt?.failure == .timedOut ||
                attempt?.expired() == true
            if let event = handoff.resume(waitingForPeer: waitingForPeer, reachedPeer: reachedPeer, expired: expired) {
                journey.record(.handoff(event))
            }
        }
    }

    private var needsModeCheck: Bool {
        modeDisabled || (!returning && !completedModeStep && model.devices.isEmpty && !model.hasSession)
    }

    private var busy: Bool { [.starting,.reveal,.preparingPairing,.pairing,.finding].contains(stage) }
    private var pairingStep: Bool { stage == .pair || stage == .pairing }
    private var showingMode: Bool { stage == .reveal || (stage == .welcome && modeDisabled) }
    private var compactHeader: Bool { pairingStep || showingMode }
    private var deviceName: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }
    private var appName: String { Bundle.main.object(forInfoDictionaryKey:"CFBundleDisplayName") as? String ?? "SkyPhone" }
    private var title: String {
        switch stage {
        case .welcome:
            if modeDisabled { "开启开发者模式" }
            else if recovery == .pairAgain { "重新配对此 iPhone" }
            else { returning ? "重新连接 iPhone" : "允许 SkyPhone 控制手机" }
        case .reveal: discoveryStatus == .denied ? "允许访问本地网络" : "开启开发者模式"
        case .preparingPairing: "准备配对"
        case .starting: "正在设置 SkyPhone"
        case .pair: "配对此 \(deviceName)"
        case .pairing:
            model.pairingAttempt?.phase == .saving ? "正在保存配对" :
                (waitingForPeer && handoff.offerHelp ? "等待批准" :
                    (model.advertising ? "请在设置中批准" : "正在开始配对"))
        case .expired: model.pairingAttempt?.failure == .deviceLocked ? "设备已锁定" : "配对超时"
        case .choose: "这是哪台 iPhone？"
        case .finding: preparingImage ? "正在准备 iPhone" : "正在检查 iPhone"
        case .ready: "设置完成"
        case .failed where cellularTarget != nil: waitingForRoute ? "等待连接 Wi-Fi" : (retryHint == .retry ? "已连接 Wi-Fi" : CellularStartup.pauseTitle)
        case .failed where showSavedWiFiHint: wifi.verificationHint.title
        case .failed where discoveryMiss: "找不到你的 \(deviceName)"
        case .failed: missingImage == nil ? "请再试一次" : (offeringPreparation ? "准备手机控制" : "准备已停止")
        }
    }
    private var discoveryMiss: Bool {
        phoneCheck == .discovery && journey.supportID == "FIND-01" &&
            cellularTarget == nil && missingImage == nil && !retryPair && !restoreData
    }
    private var modeDetail: String { "\(appName) 需要此权限才能控制你的 \(deviceName)。" }
    private var detail: String? {
        switch stage {
        case .welcome:
            if modeDisabled { return modeDetail }
            if recovery == .pairAgain { return recovery.guidance }
            return returning ? "将使用已保存的配对。请保持 iPhone 解锁并开启 Wi-Fi。" : "SkyPhone 需要通过本地连接读取屏幕并替你点击。何时与 OpenAI 共享由你决定。"
        case .reveal:
            return discoveryStatus == .denied ? "需要此权限才能找到这台 iPhone。" : modeDetail
        case .preparingPairing: return nil
        case .starting: return "请批准系统请求。可能需要输入 iPhone 解锁密码。"
        case .pair: return nil
        case .pairing:
            if model.pairingAttempt?.phase == .saving { return "正在完成连接，请保持 iPhone 解锁。" }
            return !model.advertising ? "配对开始前请保持 SkyPhone 打开。" : nil
        case .expired: return "请保持 \(deviceName) 解锁。点「重试配对」，再回到「设置 → 隐私与安全性 → 开发者模式」。"
        case .choose: return "只选择你手中这台 iPhone。"
        case .finding:
            if let phoneCheck { return phoneCheck.rawValue + "…请保持 SkyPhone 打开并解锁 iPhone。" }
            return preparingImage ? (preparationStep?.activity ?? "正在连接 iPhone") + "…请停留在此页面并保持 iPhone 解锁。" : "请保持 Wi-Fi 开启，正在检查屏幕和触控。"
        case .ready where restoreData: return "iPhone 已连接。" + CellularStartup.restoreHint
        case .ready: return "iPhone 已连接。只有开始实时会话时，才会向 OpenAI 共享屏幕。"
        case .failed where cellularTarget != nil && waitingForRoute:
            return "等 Wi-Fi 图标出现后，点「重试连接」。"
        case .failed where cellularTarget != nil && retryHint == .retry:
            return "请保持 iPhone 解锁，点「重试连接」使用已保存的配对。"
        case .failed where showSavedWiFiHint: return wifi.verificationHint.detail
        case .failed where discoveryMiss: return "请保持 Wi-Fi 开启，解锁 \(deviceName) 后重试。"
        case .failed: return restoreData ? CellularStartup.restoreHint + " " + issue : issue
        }
    }
    private var offeringPreparation: Bool {
        stage == .failed && missingImage != nil && preparationStep == nil && connectionSource != .preparation
    }

    private var symbol: String {
        switch stage {
        case .reveal where discoveryStatus == .denied: "network"
        case .welcome, .starting, .reveal: "lock.shield.fill"
        case .pair, .pairing: "gearshape.fill"
        case .ready: "checkmark"
        case .expired: "clock.arrow.circlepath"
        case .failed where offeringPreparation: "iphone"
        case .failed: "arrow.clockwise"
        default: "iphone"
        }
    }

    private var startupPhase: SetupJourney.StartupPhase? {
        guard phoneCheck == .firstFrame, journey.supportID == "LINK-01" else { return nil }
        return model.startupFailurePhase ?? .unknown
    }

    private var setupReport: String {
        let device = UIDevice.current
        let build = Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? "unknown"
        let vpn = model.localConnection.status == .connected ? "connected" : "未连接"
        let network = (stage == .reveal && discoveryStatus == .denied) || model.lastFailure == .localNetworkDenied ? "denied" : "unknown"
        return [
            "SkyPhone \(build), \(device.model), \(device.systemName) \(device.systemVersion)",
            "当前 VPN：\(vpn)，本地网络权限：\(network)",
            journey.supportID.map { "支持编号：" + $0 },
            connectionSource.map { "连接来源：" + $0.rawValue },
            startupPhase.map { "上次启动阶段：" + $0.rawValue },
            phoneCheck.map { "上次检查：" + $0.rawValue }, model.pairingSummary, journey.summary
        ].compactMap { $0 }.joined(separator:"\n")
    }

    @ViewBuilder private var reportButton: some View {
        if SendFeedback.endpoint != nil {
            Button("报告设置问题") { showingFeedback = true }
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing:20) {
                if stage != .ready && stage != .failed && !returning {
                    HStack(spacing:6) {
                        ForEach(1...3,id:\.self) { i in
                            Capsule().fill(i <= stage.progress ? Color.blue : Color.blue.opacity(0.14)).frame(height:5)
                        }
                    }.frame(width:116).accessibilityLabel("第 \(stage.progress) 步，共 3 步")
                }
                if stage != .pairing || !model.advertising {
                    Image(systemName:symbol).font(.system(size:compactHeader ? 25 : 36,weight:.medium))
                        .foregroundStyle(.white).frame(width:compactHeader ? 58 : 86,height:compactHeader ? 58 : 86)
                        .background(LinearGradient(colors:[.cyan,.blue,.indigo],startPoint:.topLeading,endPoint:.bottomTrailing),in:Circle())
                        .shadow(color:.blue.opacity(0.2),radius:14,y:7).accessibilityHidden(true)
                }
                VStack(spacing:10) {
                    Text(title).font(.title.bold()).tracking(-0.6).accessibilityAddTraits(.isHeader)
                    if let detail {
                        Text(detail).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    }
                }.multilineTextAlignment(.center)
                if busy && stage != .reveal && !(stage == .pairing && model.advertising) { ProgressView().accessibilityLabel(title) }
                if stage == .failed, missingImage != nil, preparationStep == .download {
                    DownloadConnectionCheck()
                }
                if stage == .failed, cellularTarget != nil, retryHint == .original, !waitingForRoute {
                    Text(CellularStartup.pauseNote).font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).fixedSize(horizontal:false,vertical:true)
                }
                if stage == .expired || showingMode,
                   let reference = journey.supportID, let url = journey.troubleshootingURL {
                    Link("排查问题：" + reference, destination: url)
                        .font(.subheadline.weight(.medium))
                        .frame(minHeight: 44)
                }
                if model.chatGPTUnreachable && !busy && (stage != .welcome || model.possibleVPNConflict) {
                    VStack(spacing: 6) {
                        Text(model.vpnRecoveryHint).font(.subheadline).fixedSize(horizontal:false,vertical:true)
                        if stage != .failed || offeringPreparation {
                            VPNRecoveryActions(model:model, disconnect:disconnect)
                        }
                    }.padding().background(.thinMaterial, in: RoundedRectangle(cornerRadius:16))
                }
                instructions
                if showingMode { buttons }
            }.padding(.horizontal,24).padding(.vertical,20).frame(maxWidth:.infinity)
        }
        // Start pairing instructions at the top even if the instructions were scrolled.
        .id(stage == .pairing)
        .background(LinearGradient(
            colors:[colorScheme == .dark ? Color.blue.opacity(0.15) : Color(red:0.9,green:0.95,blue:1),
                    Color(uiColor:.systemBackground)],
            startPoint:.top,endPoint:.bottom
        ).ignoresSafeArea())
        .safeAreaInset(edge:.bottom) {
            if !busy && !showingMode && stage != .choose && stage != .pair {
                VStack(spacing:12) { buttons }.frame(maxWidth:.infinity)
                    .padding(.horizontal,24).padding(.vertical,12)
            }
        }
        .navigationTitle("手机设置").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement:.cancellationAction) {
                Button((busy && stage != .reveal) || stage == .choose ? "取消" : "关闭") {
                    if stage == .pairing, model.pairing, !model.pairedNow {
                        model.pairingFailed(.cancelled, cancellationSource: .setupClosed)
                    }
                    journey.record(.exited)
                    if stage == .starting && recovery == .none && model.localConnection.status != .connected { recovery = .vpn }
                    if stage == .reveal { endDiscovery() }
                    else if busy || stage == .choose { disconnect() }
                    dismiss()
                }
            }
            if !busy && (stage != .failed || offeringPreparation) && (model.hasSession || !model.devices.isEmpty || model.localConnection.status == .connected) {
                ToolbarItem(placement:.primaryAction) {
                    Menu {
                        setupControls
                    } label: { Image(systemName:"ellipsis.circle") }.accessibilityLabel("更多选项")
                }
            }
        }
        .inlineVPNChoice(vpnChoice, offerDownload: !returning && !simulatedVPN)
        .interactiveDismissDisabled(busy)
        .onReceive(NotificationCenter.default.publisher(for: LocalPairing.connected)) { _ in
            guard waitingForPeer else { return }
            LocalPairing.allow(false)
            model.pairingAdvanced(.peerConnected)
            journey.record(.step(.peer))
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            LocalPairing.allow(false)
            if waitingForPeer { model.interruptWaitingForUnlock() }
        }
        .onChange(of: phase) { _, phase in
            recordHandoff(phase)
            if phase == .active && returningFromNetworkSettings && stage == .reveal && discoveryStatus == .denied {
                returningFromNetworkSettings = false
                retryDiscovery(.discoveryRetry)
            }
        }
        // Browse during the instructions, without adding a delay to pairing.
        .onChange(of: phase == .active && (pairingStep || stage == .expired), initial: true) { _, needed in
            nearbyHosts?.cancel()
            nearbyHosts = needed ? PairingHostLabel.browse() : nil
        }
        .onDisappear {
            nearbyHosts?.cancel()
            nearbyHosts = nil
            if !showModeHelp && !tools && !showingFeedback { journey.record(.exited) }
            if stage == .reveal { endDiscovery() }
        }
        .task {
            guard continueToNotifications != nil, !returning, SessionNotifications.preferred else { return }
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            offerNotifications = settings.authorizationStatus == .notDetermined
        }
        .onAppear {
            journey.start(returning:returning)
            guard stage == .welcome else { return }
            guard !modeDisabled else { return }
            // A cached frame must not bypass an outstanding reconnect.
            if recovery == .pairAgain { return }
            if reconnectOnOpen && returning && !startedReconnect && recovery == .none {
                startedReconnect = true
                begin(checkRoute:true)
                return
            }
            if recovery == .none && model.phoneReady { journey.record(.step(.ready)); stage = .ready }
            else if model.localConnection.status == .connected && model.initialized && !model.hasSession {
                if model.devices.isEmpty { showUnpairedSetup() }
                else if model.devices.count > 1 || (UserDefaults.standard.string(forKey:"glide.lastPhone").map { saved in
                    !model.devices.contains { $0.id.rawValue == saved }
                } ?? false) { journey.record(.step(.choose)); stage = .choose }
            }
            else if model.agentRun != nil { tools = true }
        }
        .onChange(of:model.phoneReady) { _, ready in
            if stage == .ready && !ready && !tools { stage = .welcome }
        }
        .task { await observeWiFi() }
        .task(id: watchingRetry) { await observeRetryRoute() }
        .onChange(of: wifi.path) { _, _ in resumeDiscoveryIfNeeded() }
        .onChange(of: discoveryFailed) { _, _ in resumeDiscoveryIfNeeded() }
        .onChange(of: canResumeDiscovery) { _, _ in resumeDiscoveryIfNeeded() }
        .sheet(isPresented:$showPreparationDetails) {
            PreparationDetails {
                showPreparationDetails = false
                journey.record(.recovery(.checkWithoutDownload))
                begin()
            }
        }
        .sheet(isPresented:$showingFeedback) {
            if let endpoint = SendFeedback.endpoint {
                NavigationStack {
                    SendFeedback(endpoint:endpoint, pairingSummary:setupReport, diagnostics:true)
                        .toolbar {
                            ToolbarItem(placement:.cancellationAction) {
                                Button("关闭") { showingFeedback = false }
                            }
                        }
                }
            }
        }
        .sheet(isPresented:$showModeHelp) {
            NavigationStack {
                ScrollView {
                    VStack(alignment:.leading,spacing:16) {
                        Text("先检查此 \(deviceName)").font(.title.bold()).accessibilityAddTraits(.isHeader)
                        item("wifi","检查 Wi-Fi","打开「设置 → Wi-Fi」，开启 Wi-Fi 并加入网络。")
                        item("network","允许访问本地网络","在「设置 → 隐私与安全性 → 本地网络」中开启 \(appName)。")
                        primary("在此 \(deviceName) 上重试") {
                            showModeHelp = false
                            retryDiscovery(.retryAfterHelp)
                        }
                        Divider()
                        Text("可选的 Mac 设置").font(.title.bold()).accessibilityAddTraits(.isHeader)
                        item("1.circle.fill","连接你的 \(deviceName)","使用数据线连接到装有 Xcode 的可信 Mac。如有提示，请点「信任」。")
                        item("2.circle.fill","在 Xcode 中开始配对","选择 Xcode → Open Developer Tool → Device Hub。选中你的 \(deviceName)，如有 Pair 按钮请点按。")
                        item("3.circle.fill","再次检查设置","在 \(deviceName) 上重新打开「设置 → 隐私与安全性」，查找「开发者模式」。")
                        Link("Apple 开发者模式指南",destination:URL(string:"https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device")!)
                            .font(.subheadline.weight(.semibold)).frame(minHeight:44)
                    }.padding(24)
                }
                .navigationTitle("找不到开发者模式？").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("完成") { showModeHelp = false } }
            }.presentationDetents([.large])
        }
        .sheet(isPresented:$tools,onDismiss:{ stage = model.phoneReady ? .ready : .welcome }) {
            NavigationStack {
                ScrollView { GlidePanel(model:model).padding() }
                    .navigationTitle("其他控制选项").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("完成") { tools = false } }
            }
        }
    }

    @ViewBuilder private var instructions: some View {
        switch stage {
        case .welcome where modeDisabled:
            developerModeInstructions
        case .welcome, .starting:
            VStack(spacing:18) {
                #if SKY_EXTERNAL
                item("shield","使用现有 VPN","请开启小火箭的「包含路由 10.7.0.1/32」，重新连接后继续。")
                #else
                item("shield","VPN 配置","若系统询问是否允许设置本机控制，请点「允许」。")
                #endif
                item("network","本地网络","点「允许」，以便 SkyPhone 找到这台 iPhone。")
            }.card()
        case .reveal where discoveryStatus == .denied:
            VStack(alignment:.leading,spacing:16) {
                item("1.circle.fill","开启本地网络","使用下方按钮打开 SkyPhone 的系统设置。")
                Divider()
                item("2.circle.fill","返回 SkyPhone","返回后将自动重新检查。")
            }.card()
        case .reveal:
            developerModeInstructions
        case .expired:
            EmptyView()
        case .pair:
            Text("请在这台 \(deviceName) 的开发者模式中批准 SkyPhone。")
                .multilineTextAlignment(.center)
            primary("开始配对") { retryWaitingPairing() }
        case .pairing:
            if model.advertising && (waitingForPeer || model.pairingAttempt?.phase == .peerConnected) {
                VStack(alignment:.leading,spacing:14) {
                    item("1.circle.fill", waitingForPeer && handoff.offerHelp ? "返回设置" : "打开设置",
                         "隐私与安全性 → 开发者模式")
                    Divider()
                    item("2.circle.fill","点「与 \(model.pairingHostName) 配对」","请批准配对。如需密码，请输入这台 \(deviceName) 的锁屏密码。")
                    Divider()
                    item("3.circle.fill","返回 \(appName)","将自动检查连接。")
                }.card()
                if model.pairingAttempt?.phase == .peerConnected {
                    Text("即将完成配对…").font(.subheadline)
                } else if waitingForPeer {
                    Menu {
                        Button("找不到开发者模式？") { retryDiscovery(.pairingModeMissing) }
                        Button("重新开始配对", action: restartWaitingPairing)
                    } label: {
                        Label("配对帮助",systemImage:"questionmark.circle")
                            .font(.subheadline.weight(.medium)).frame(minHeight:44)
                    }.tint(.blue)
                }
            }
        case .choose:
            ForEach(model.devices) { device in
                Button(device.name) { work = Task { await find(device) } }.buttonStyle(.bordered)
            }
        case .ready:
            VStack(spacing:16) {
                if model.localConnection.usingExistingRoute {
                    item("shield.lefthalf.filled","正在使用当前 VPN","已通过你的 VPN 连接到这台 iPhone。")
                }
                item("checkmark.circle.fill","屏幕已连接","已能在本机读取屏幕。")
                item("hand.tap.fill","触控已就绪","会话期间可返回 SkyPhone 停止共享。")
            }.card()
        default: EmptyView()
        }
    }

    private var developerModeInstructions: some View {
        VStack(alignment:.leading,spacing:12) {
            if retriedDiscovery {
                item("1.circle.fill","再次检查设置","请退回系统设置首页，再打开「隐私与安全性 → 开发者模式」，按提示开启。")
            } else {
                item("1.circle.fill","检查开发者模式","如果已开启，请点「继续」。否则请前往「设置 → 隐私与安全性 → 开发者模式」开启。")
            }
            if !modeDisabled {
                Button {
                    withAnimation { helpExpanded.toggle() }
                    if helpExpanded { retryDiscovery(.discoveryHelpExpanded) }
                } label: {
                    HStack {
                        Text("看不到开发者模式？")
                        Spacer(minLength:4)
                        Image(systemName:"chevron.right")
                            .rotationEffect(.degrees(helpExpanded ? 90 : 0))
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight:44)
                    .contentShape(Rectangle())
                }
                .font(.subheadline.weight(.semibold))
                .tint(.blue)
                .padding(.leading,38)
                .accessibilityValue(helpExpanded ? "已展开" : "已收起")
                .accessibilityHint(helpExpanded ? "收起帮助。" : "显示帮助，并尝试在设置中显示开发者模式。")
                if helpExpanded {
                    VStack(spacing:8) {
                        HStack {
                            if discoveryStatus == .checking { ProgressView().controlSize(.small) }
                            Text(discoveryFailed && wifi.path == .unavailable
                                 ? "在「设置 → Wi-Fi」中加入网络后返回 SkyPhone。"
                                 : discoveryStatus.message)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal:false,vertical:true)
                        }
                        Button("还是找不到？") {
                            journey.record(.recovery(.macHelp))
                            showModeHelp = true
                        }
                        .frame(minHeight:44)
                        .accessibilityHint("查看 Wi-Fi、本地网络和可选的 Mac 操作步骤。")
                        Button(action:{ retryDiscovery(.discoveryRetry) }) {
                            Label("重新查找开发者模式",systemImage:"arrow.clockwise")
                                .multilineTextAlignment(.center)
                                .frame(maxWidth:.infinity,minHeight:36)
                        }
                        .buttonStyle(.bordered)
                        .disabled(discoveryStatus == .checking)
                        reportButton
                    }
                    .font(.subheadline.weight(.semibold))
                }
            }
            Divider()
            item("2.circle.fill","返回 \(appName)", needsPairingRetry
                 ? "开启开发者模式后返回这里，点「重试配对」。"
                 : "开启后返回并点「继续」开始配对。")
            if modeDisabled { reportButton }
        }.card()
    }

    @ViewBuilder private var setupControls: some View {
        if model.hasSession || model.agentRun != nil {
            Button("其他控制选项",systemImage:"slider.horizontal.3") { tools = true }
        }
        if stage == .failed && model.chatGPTUnreachable && !offeringPreparation {
            Button("断开 SkyPhone VPN", role:.destructive) {
                if model.localConnection.usingExistingRoute { model.clearVPNWarning() }
                else { disconnect() }
            }
        } else if model.hasSession || model.localConnection.status == .connected {
            Button("断开连接",systemImage:"power",role:.destructive) { disconnect() }
        }
        if !model.devices.isEmpty && !(stage == .failed && retryPair) {
            Button("重新配对",systemImage:"arrow.clockwise") { journey.record(.recovery(.pairAgain)); begin(forcePair:true) }
        }
    }

    private var connectionHelp: some View {
        Menu {
            if openSettings {
                Button("打开设置", systemImage:"gear") {
                    journey.record(.recovery(.openSettings))
                    UIApplication.shared.open(URL(string:UIApplication.openSettingsURLString)!)
                }
            }
            if let reference = journey.supportID, let url = journey.troubleshootingURL {
                Link("排查问题：" + reference, destination:url)
            }
            if missingImage != nil {
                Button("了解更多", systemImage:"info.circle") { showPreparationDetails = true }
            }
            if model.chatGPTUnreachable {
                Button("重新检查", systemImage:"arrow.clockwise") { model.checkVPNReachability() }
                    .disabled(model.checkingVPN)
            }
            reportButton
            Section { setupControls }
        } label: {
            Label("连接帮助",systemImage:"questionmark.circle").frame(minHeight:44)
        }.menuOrder(.fixed)
    }

    private func retryDiscovery(_ source: SetupJourney.Recovery) {
        // A menu action can arrive after the peer connected or setup moved on.
        if stage == .pairing || source == .pairingModeMissing {
            guard source == .pairingModeMissing, phase == .active, waitingForPeer, !model.pairedNow else { return }
            // A fresh pairing host owns a different challenge. Do not count
            // deliberate Developer Mode recovery as abandoning setup.
            model.pairingFailed(.developerModeRetry)
            needsPairingRetry = true
        }
        journey.record(.recovery(source))
        retriedDiscovery = true
        helpExpanded = true
        reveal()
    }

    private func item(_ icon:String,_ name:String,_ body:String) -> some View {
        HStack(alignment:.top,spacing:12) {
            Image(systemName:icon).font(.title3).foregroundStyle(.blue).frame(width:26)
            VStack(alignment:.leading,spacing:4) {
                Text(name).font(.headline)
                Text(body).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    @ViewBuilder private var buttons: some View {
        switch stage {
        case .welcome where modeDisabled:
            primary("继续") { journey.record(.step(.continued)); continueAfterModeCheck() }
        case .reveal where discoveryStatus == .denied:
            primary("打开 SkyPhone 设置") {
                returningFromNetworkSettings = true
                journey.record(.recovery(.openSettings))
                UIApplication.shared.open(URL(string:UIApplication.openSettingsURLString)!) { opened in
                    if !opened { returningFromNetworkSettings = false }
                }
            }
            Menu {
                Button("重试") { retryDiscovery(.discoveryRetry) }
                Button("开发者模式帮助") { journey.record(.recovery(.macHelp)); showModeHelp = true }
                reportButton
            } label: {
                Label("需要帮助？",systemImage:"questionmark.circle").font(.subheadline.weight(.medium)).foregroundStyle(.secondary).frame(minHeight:44)
            }.tint(.secondary)
        case .reveal:
            primary(needsPairingRetry ? "重试配对" : "继续") {
                journey.record(.step(.continued))
                if needsPairingRetry { journey.record(.recovery(.pairingRetryRequested)) }
                endDiscovery(continueSetup:true)
            }
        case .welcome:
            if recovery == .pairAgain {
                primary("重新配对") { journey.record(.recovery(.pairAgain)); begin(forcePair:true) }
            } else {
                primary(returning ? "重新连接" : "继续") { begin() }
            }
        case .expired:
            primary("重试配对") {
                guard stage == .expired, !model.pairedNow else { return }
                journey.record(.recovery(.pairingRetryRequested))
                retryWaitingPairing()
            }
        case .ready:
            if offerNotifications, let continueToNotifications {
                primary("继续", action:continueToNotifications)
            } else {
                primary("完成") { dismiss() }
            }
        case .failed:
            if let phone = cellularTarget {
                primary("重试连接") { retryLocalSetup(phone) }
                    .disabled(retryHint == .checking)
            } else if let phone = missingImage {
                primary(offeringPreparation ? "准备 iPhone" : "重新准备") {
                    journey.record(.recovery(.preparePhone))
                    work = Task { await find(phone, prepareImage:true) }
                }
                if offeringPreparation {
                    Button { showPreparationDetails = true } label: {
                        Label("了解更多", systemImage:"info.circle").frame(minHeight:44)
                    }
                }
            } else {
                primary(retryPair ? (connectionSource == .saved ? "重新配对" : "重试配对") : "重试") {
                    journey.record(.recovery(retryPair ? .pairAgain : .retry))
                    begin(forcePair:retryPair)
                }
            }
            if !offeringPreparation { connectionHelp }
        default: EmptyView()
        }
    }

    private func primary(_ text:String, action:@escaping ()->Void) -> some View {
        Button(action:action) {
            Text(text).font(.headline).frame(maxWidth:.infinity,minHeight:56)
                .foregroundStyle(.white).background(Color(red:0.14,green:0.35,blue:0.88),in:RoundedRectangle(cornerRadius:20))
        }.disabled(model.closing)
    }

    private func showUnpairedSetup() {
        if needsModeCheck {
            helpExpanded = false
            retriedDiscovery = false
            reveal()
        } else {
            journey.record(.step(.pair))
            stage = .pair
        }
    }

    // Publication alone doesn't
    // confirm local visibility, and neither signal tells us the iOS switch state.
    private func reveal() {
        let previous = work
        previous?.cancel()
        discoveryStatus = .checking
        journey.record(.step(.mode))
        stage = .reveal
        work = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            await model.cancelPairing()
            guard !Task.isCancelled else { return }
            await model.prepare()
            guard !Task.isCancelled else { return }
            // Saved devices can load asynchronously during first preparation.
            if !retriedDiscovery && !needsModeCheck {
                stage = .welcome
                return
            }
            guard model.canStart, let name = try? await model.pairingServiceName(),
                  !Task.isCancelled, model.canStart else {
                if !Task.isCancelled {
                    journey.record(.blocked(.discoveryUnavailable))
                    discoveryStatus = .unavailable
                    helpExpanded = true
                }
                return
            }
            #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("-simulateDiscoveryDenied") {
                showDiscoveryDenial()
                return
            }
            #endif
            let parameters = NWParameters.tcp
            parameters.includePeerToPeer = true
            let browser = NWBrowser(for: .bonjour(type:"_remotepairing-pairable-host._tcp", domain:"local."), using:parameters)
            browser.start(queue:.main)
            defer { browser.cancel() }
            model.startPairing(discoveryOnly:true)
            var visibleLocally = false
            let start = ContinuousClock.now
            while model.pairing && !Task.isCancelled {
                // An empty browse alone says nothing about permission.
                switch browser.state {
                case .waiting(.dns(-65570)), .failed(.dns(-65570)):
                    showDiscoveryDenial()
                    await model.cancelPairing()
                    return
                default: break
                }
                if !visibleLocally && model.advertising && browser.browseResults.contains(where: {
                    guard case let .service(found, _, _, _) = $0.endpoint else { return false }
                    return found == name
                }) {
                    discoveryStatus = .visibleLocally
                    visibleLocally = true
                    journey.record(.step(.visible))
                }
                if start.duration(to:.now) > .seconds(visibleLocally ? 120 : 20) { break }
                do { try await Task.sleep(for:.milliseconds(200)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            let denied = model.lastFailure == .localNetworkDenied
            await model.cancelPairing()
            guard !Task.isCancelled else { return }
            if denied {
                showDiscoveryDenial()
            } else if visibleLocally {
                discoveryStatus = .stopped
            } else {
                journey.record(.blocked(.discoveryNotVisible))
                discoveryStatus = .notVisible
                helpExpanded = true
            }
        }
    }

    private func showDiscoveryDenial() {
        journey.record(.blocked(.localNetworkDenied))
        discoveryStatus = .denied
        helpExpanded = true
    }

    private func continueAfterModeCheck() {
        retriedDiscovery = false
        if needsPairingRetry {
            needsPairingRetry = false
            begin(forcePair:true, refreshed:true)
        } else if modeDisabled {
            modeDisabled = false
            begin()
        } else {
            completedModeStep = true
            if (simulatedVPN || model.localConnection.status == .connected) && model.initialized && model.devices.isEmpty {
                pair()
            } else {
                // Recheck the tunnel if Settings interrupted the connection.
                begin()
            }
        }
    }

    private func endDiscovery(continueSetup:Bool = false) {
        let previous = work
        previous?.cancel()
        stage = .preparingPairing
        work = Task {
            await previous?.value
            await model.cancelPairing()
            guard !Task.isCancelled else { return }
            if continueSetup { continueAfterModeCheck() } else { stage = .welcome }
        }
    }

    private func disconnect() {
        cellularTarget = nil
        showSavedWiFiHint = false
        restoreData = false
        work?.cancel()
        model.clearVPNWarning()
        model.localConnection.disconnect()
        stage = .welcome
        work = Task { await model.stop() }
    }

    private var simulatedVPN: Bool {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-simulateSetupVPN") { return true }
        #endif
        return false
    }

    private var discoveryFailed: Bool {
        stage == .reveal && (discoveryStatus == .unavailable || discoveryStatus == .notVisible)
    }

    private var canResumeDiscovery: Bool {
        phase == .active && !showModeHelp && !showingFeedback && !tools
    }

    private func resumeDiscoveryIfNeeded() {
        if wifi.shouldRetry(failedDiscovery:discoveryFailed, canResume:canResumeDiscovery) {
            retryDiscovery(.wifiRestored)
        }
    }

    // Observe while the sheet is visible. Never wait for this callback to start
    // the route check. A Wi-Fi-specific path can be down on a usable local VPN.
    private func observeWiFi() async {
        let monitor = NWPathMonitor(requiredInterfaceType:.wifi)
        let (stream, sink) = AsyncStream<SetupJourney.WiFiRecovery.Path>.makeStream(
            bufferingPolicy:.bufferingNewest(1))
        monitor.pathUpdateHandler = { path in
            switch path.status {
            case .satisfied: sink.yield(.available)
            case .unsatisfied: sink.yield(.unavailable)
            default: sink.yield(.unknown)
            }
        }
        monitor.start(queue:DispatchQueue(label:"skyphone.setup.wifi"))
        defer { monitor.cancel(); sink.finish() }
        for await path in stream {
            guard !Task.isCancelled else { return }
            wifi.path = path
        }
    }

    private func begin(forcePair:Bool = false, refreshed:Bool = false, checkRoute:Bool = false) {
        cellularTarget = nil
        showSavedWiFiHint = false
        restoreData = false
        phoneCheck = nil
        connectionSource = nil
        preparationStep = nil
        missingImage = nil
        stage = .starting
        openSettings = false
        retryPair = false
        // A timeout is shown immediately. Serialize a subsequent retry with
        // the previous transport shutdown, even when disconnect takes time.
        let previous = work
        work = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            if model.hasSession || model.agentRun != nil || model.initialized { await model.stop() }
            guard !Task.isCancelled else { return }
            if !simulatedVPN && !returning && model.localConnection.status != .connected {
                journey.record(.wifi(wifi.path))
            }
            journey.record(.step(.vpn))
            do {
                #if DEBUG && targetEnvironment(simulator)
                if simulatedVPN && ProcessInfo.processInfo.arguments.contains("-simulateVPNConflict") {
                    guard await vpnChoice.confirm() else { throw CancellationError() }
                }
                #endif
                if !simulatedVPN {
                    if checkRoute {
                        try await model.localConnection.repairLocalRoute {
                            !model.backgrounded && !model.closing && !model.hasSession && !model.connecting
                        }
                        try Task.checkCancellation()
                        guard !model.backgrounded else { throw CancellationError() }
                    }
                    try await model.connectLocalVPN(confirmSwitch: vpnChoice.confirm, onConflict: vpnChoice.recover)
                }
            } catch is CancellationError {
                if !Task.isCancelled {
                    if recovery == .none { recovery = .vpn }
                    stage = .welcome
                }
                return
            } catch {
                if !Task.isCancelled {
                    if recovery == .none { recovery = .vpn }
                    journey.record(.blocked(.vpnFailed))
                    #if SKY_EXTERNAL
                fail("请连接 Wi-Fi，在小火箭「设置 → 其它」中开启「包含路由 10.7.0.1/32」，断开再重连小火箭，然后点「重试」。")
                #else
                fail(wifi.path == .unavailable
                         ? "无法连接。请在「设置 → Wi-Fi」中加入网络后点「重试」。如需添加 VPN，请按提示批准。"
                         : "无法连接。重试时若需要添加 VPN 配置，请点「允许」。若必须使用现有 VPN，请先联系服务商或网络管理员。")
                #endif
                }
                return
            }
            guard !Task.isCancelled else { return }
            if !simulatedVPN { SkyPhoneAnalytics.vpnRoute(shared:model.localConnection.usingExistingRoute) }
            journey.record(.step(.connected))
            await model.prepare()
            guard !Task.isCancelled else { return }
            guard model.initialized else { journey.record(.blocked(.networkUnavailable)); fail("请开启 Wi-Fi，并允许 SkyPhone 使用本地网络。",settings:true); return }
            model.startDiscovery()
            if forcePair {
                // Only an explicit request for a new attempt may skip the walkthrough.
                if refreshed { pair() }
                else { journey.record(.step(.pair)); stage = .pair }
            }
            else if model.devices.isEmpty { showUnpairedSetup() }
            else if model.devices.count == 1 { await find(model.devices[0]) }
            else { journey.record(.step(.choose)); stage = .choose }
        }
    }

    private func restartWaitingPairing() {
        // Claim this attempt before yielding. A stale tap must never cancel a
        // peer approval or Keychain write that arrived after the button appeared.
        guard phase == .active, waitingForPeer, !model.pairedNow else { return }
        journey.record(.recovery(.restartPairing))
        model.pairingFailed(.cancelled, cancellationSource: .restart)
        work?.cancel()
        stage = .preparingPairing
        work = Task {
            await model.cancelPairing()
            guard !Task.isCancelled, stage == .preparingPairing, !model.pairedNow else { return }
            guard phase == .active else { stage = .pair; return }
            retryWaitingPairing()
        }
    }

    private func retryWaitingPairing() {
        // Reuse a live route. A disconnected route needs the normal consent check.
        if simulatedVPN || model.localConnection.status == .connected {
            pair()
        } else {
            begin(forcePair: true, refreshed: true)
        }
    }

    private func pair() {
        guard stage != .pairing else { return }
        handoff = SetupJourney.Handoff()
        journey.record(.step(.pairing))
        stage = .pairing
        guard model.canStart else { journey.record(.blocked(.busy)); fail("请稍候再试。",pair:true); return }
        let hosts = PairingHostLabel.hosts(in: nearbyHosts)
        work = Task {
            // Freeze the advertised name and the Settings instructions together.
            var name = PairingHostLabel.base
            if !hosts.isEmpty, let own = try? await model.pairingServiceName() {
                name = PairingHostLabel.choose(ownService: own, hosts: hosts)
            }
            guard !Task.isCancelled, stage == .pairing else { return }
            if name != model.pairingHostName {
                try? await model.restartPhoneDiscovery(hostName: name)
            }
            guard !Task.isCancelled, stage == .pairing else { return }
            guard model.canStart, model.pairingHostName == name else {
                journey.record(.blocked(.busy))
                fail("请稍候再试。", pair:true)
                return
            }
            model.startPairing(journey:journey)
            while model.pairing {
                guard !Task.isCancelled else { return }
                if model.pairingAttempt?.expired() == true {
                    model.pairingFailed(.timedOut)
                    await model.cancelPairing()
                    break
                }
                do { try await Task.sleep(for:.milliseconds(250)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            guard model.pairedNow, let selected = model.justPairedDevice else {
                // A lost acknowledgement can leave a usable record. Re-enter normal
                // discovery first instead of forcing a second pairing over it.
                if model.needsPairingSaveRecovery {
                    let reason: SetupJourney.Reason = switch model.pairingAttempt?.failure {
                    case .backgroundDenied: .backgroundDenied
                    case .backgroundExpired: .backgroundExpired
                    default: .pairingRejected
                    }
                    journey.record(.blocked(reason))
                    fail("无法确认是否已保存配对。保持 iPhone 解锁，再点「重试」检查保存状态。")
                    return
                }
                switch model.pairingAttempt?.failure {
                case .deviceLocked:
                    journey.record(.blocked(.deviceLocked))
                    stage = .expired
                case .backgroundDenied, .backgroundExpired:
                    let denied = model.pairingAttempt?.failure == .backgroundDenied
                    journey.record(.blocked(denied ? .backgroundDenied : .backgroundExpired))
                    // Only replace a waiting attempt, never a pending keychain write.
                    guard model.pairingAttempt?.canRetryPairing == true else {
                        fail("配对中断，请重新配对。",pair:true)
                        return
                    }
                    stage = .expired
                case .timedOut:
                    journey.record(.blocked(model.pairingAttempt?.phase == .starting ? .advertisingTimeout : .pairingTimeout))
                    if model.pairingAttempt?.canRetryPairing == true { stage = .expired; return }
                    fail(model.pairingAttempt?.phase == .starting
                         ? "无法开始配对，请检查 Wi-Fi 和本地网络权限后重试。"
                         : "配对超时。请重试配对，并在开发者模式中再次选择 \(model.pairingHostName)。",pair:true)
                case .connectionLost, .secureConnectionFailed:
                    journey.record(.blocked(model.pairingAttempt?.failure == .connectionLost ? .connectionLost : .secureConnectionFailed))
                    fail("配对完成前连接已关闭。请保持 Wi-Fi 开启，并再次选择 \(model.pairingHostName)。",pair:true)
                case .incorrectCode:
                    journey.record(.blocked(.incorrectCode))
                    fail("配对未获批准。请再次选择 \(model.pairingHostName) 并批准请求。",pair:true)
                default:
                    explain("配对未完成。请重试配对，并在开发者模式中再次选择 \(model.pairingHostName)。",pair:true)
                }
                return
            }
            // The old rejection no longer applies once a replacement is saved.
            if recovery == .pairAgain { recovery = .verification }
            await find(selected, justPaired:true)
        }
    }

    private func observeRetryRoute() async {
        guard !Task.isCancelled else { return }
        retryHint = .original
        guard watchingRetry else { return }
        await RouteObservation.monitor { route, now in
            retryHint = route.hint(at: now)
        }
    }

    private func retryLocalSetup(_ selected: DeviceSummary) {
        guard stage == .failed, phase == .active else { return }
        stage = .starting
        work = Task {
            let path = await CellularStartup.Path.sample()
            guard !Task.isCancelled else { return }
            guard phase == .active, !model.backgrounded, model.canStart,
                  model.localConnection.status == .connected, !model.localConnection.usingExistingRoute else {
                cellularTarget = nil
                fail(CellularStartup.restoreHint + "然后重试。")
                return
            }
            guard CellularStartup.pause.accepts(path) else {
                issue = CellularStartup.pauseSteps
                stage = .failed
                return
            }
            cellularTarget = nil
            restoreData = path == .offline
            journey.record(.recovery(restoreData ? .cellularOfflineRetry : .cellularWiFiRetry))
            await find(selected, localRetry:true)
        }
    }

    private func find(_ selected: DeviceSummary, prepareImage: Bool = false, justPaired: Bool = false,
                      localRetry: Bool = false) async {
        preparationStep = nil
        missingImage = nil
        phoneCheck = nil
        let source: SetupJourney.ConnectionSource = prepareImage ? .preparation : (justPaired ? .newPairing : .saved)
        connectionSource = source
        preparingImage = prepareImage
        defer {
            preparingImage = false
        }
        journey.record(.step(.finding))
        if prepareImage { journey.record(.step(.prepare)) }
        while model.backgrounded {
            do { try await Task.sleep(for:.milliseconds(200)) } catch { return }
        }
        stage = .finding
        do {
            try Task.checkCancellation()
            try await model.waitForPhone(selected, preparingImage:prepareImage, savedPairing:source == .saved, localRetry:localRetry, check: { check in
                phoneCheck = check
                journey.record(.step(check.diagnosticStep))
            }) { step in
                phoneCheck = nil
                preparationStep = step
                journey.record(.step(step.diagnosticStep))
            }
            guard !Task.isCancelled else { return }
            if justPaired { model.pairingAdvanced(.ready) }
            journey.record(.step(.ready))
            returning = true
            recovery = .none
            onConnectionVerified?()
            stage = .ready
            return
        } catch let issue as DiscoveryIssue {
            guard !Task.isCancelled else { return }
            if justPaired { model.pairingFailed(.connectionFailed) }
            if let step = PhoneSetupRecovery(issue:issue) { recovery = step }
            let reason: SetupJourney.Reason = switch issue {
            case .localNetworkDenied: .localNetworkDenied
            case .vpnDisconnected: .vpnFailed
            case .verificationRejected: .authenticationFailed
            case .verificationFailed: .secureConnectionFailed
            case .browserStopped: .discoveryUnavailable
            case .noResponse: source.discoveryFailure
            }
            journey.record(.blocked(reason))
            if issue == .verificationFailed, phoneCheck == .discovery, !prepareImage, !localRetry,
               !model.localConnection.usingExistingRoute,
               CellularStartup.eligible(await model.verification(for:selected.id.rawValue)?.1),
               await CellularStartup.Path.sample() == .cellular,
               !Task.isCancelled, phase == .active, !model.backgrounded, model.canStart,
               model.localConnection.status == .connected, !model.localConnection.usingExistingRoute {
                cellularTarget = selected
                journey.record(.recovery(.cellularOffered))
                fail("配对已保存。" + CellularStartup.pauseSteps)
                return
            }
            guard !Task.isCancelled else { return }
            fail(issue.guidance, settings:issue == .localNetworkDenied || issue == .noResponse,
                 pair:issue == .verificationRejected,
                 savedWiFiHint:issue == .verificationFailed && source == .saved &&
                     phoneCheck == .discovery && !localRetry && !restoreData && wifi.path != .available)
            return
        } catch GlideReconnectError.busy {
            if justPaired { model.pairingFailed(.connectionFailed) }
            journey.record(.blocked(.busy))
            // The active preparation owns its connection and consent.
            fail("手机控制正忙，请等待准备完成后重试。")
            return
        } catch {
            guard !Task.isCancelled else { return }
        }
        let failure = model.lastFailure
        if failure == nil, let check = phoneCheck, check != .discovery {
            if justPaired { model.pairingFailed(.connectionFailed) }
            journey.record(.blocked(check.failure))
            fail(check.rawValue + "超时。" + check.recovery, settings:true)
            if model.hasSession || model.connecting { await model.stop() }
            return
        }
        if model.hasSession || model.connecting { await model.stop() }
        guard !Task.isCancelled else { return }
        // Discovery precedes connect(), which resets lastFailure. An earlier
        // attempt's transport error cannot explain this discovery timeout.
        if phoneCheck == .discovery {
            if justPaired { model.pairingFailed(.connectionFailed) }
            journey.record(.blocked(source.discoveryFailure))
            let hint = source == .saved ? "如果你在开发者模式中移除了 SkyPhone，请点「重新配对」。否则请检查 Wi-Fi 和本地网络权限后重试。" : PhoneCheck.discovery.recovery
            fail("找不到已配对的 iPhone。" + hint, settings:true)
            return
        }
        if let step = preparationStep,
           offersPhonePreparation(failure) ||
           failure == .connectionLost || failure == .deviceOffline || failure == nil {
            missingImage = selected
            journey.record(.blocked(step.diagnosticFailure))
            fail(step == .download ? "无法下载设置文件。" : step.activity + "\n" + step.recovery)
            return
        }
        if offersPhonePreparation(failure) {
            if justPaired { model.pairingFailed(.developerImage) }
            journey.record(.blocked(failure == .developerImageIncompatible ? .imageIncompatible : .imageRequired))
            missingImage = selected
            fail(prepareImage
                ? "无法完成设备准备。请保持解锁并重试。"
                : "只差一步即可启用屏幕和触控。")
            return
        }
        if justPaired { model.pairingFailed(.connectionFailed) }
        explain("无法连接此 iPhone。请保持 Wi-Fi 开启，解锁手机并检查 SkyPhone 的本地网络权限。",settings:true)
    }

    private func fail(_ text:String,settings:Bool = false,pair:Bool = false,savedWiFiHint:Bool = false) {
        showSavedWiFiHint = savedWiFiHint
        issue = text; openSettings = settings; retryPair = pair; stage = .failed
    }

    private func explain(_ fallback:String,settings:Bool = false,pair:Bool = false) {
        let reason: SetupJourney.Reason = switch model.lastFailure {
        case .localNetworkDenied: .localNetworkDenied
        case .developerModeDisabled: .developerModeDisabled
        case .connectionLost: .connectionLost
        case .secureConnectionFailed: .secureConnectionFailed
        case .deviceOffline: .deviceOffline
        case .deviceLocked: .deviceLocked
        case .deviceBusy: .busy
        case .developerImageUnavailable: .imageRequired
        case .developerImageIncompatible: .imageIncompatible
        case .needsPairing: .needsPairing
        case .pairingTimedOut: .pairingTimeout
        case .pairingRejected: .pairingRejected
        case .incorrectPairingCode: .incorrectCode
        case .corruptPairingRecord: .corruptRecord
        case .peerAuthenticationFailed: .authenticationFailed
        case .decoderFailed, .mediaStalled: .mediaFailed
        default: pair ? .pairingFailed : .phoneUnreachable
        }
        journey.record(.blocked(reason))
        switch model.lastFailure {
        case .localNetworkDenied: fail("请允许 SkyPhone 访问本地网络，然后返回重试。",settings:true)
        case .developerModeDisabled:
            modeDisabled = true
            stage = .welcome
        case .deviceLocked: fail("请解锁这台 iPhone 后重试。")
        case .deviceBusy: fail("请先结束其他手机控制会话，再重试。")
        case .secureConnectionFailed where phoneCheck == .firstFrame:
            fail((startupPhase ?? .unknown).guidance)
        case .secureConnectionFailed where phoneCheck == .connection:
            fail("配对已保存。已发现此 iPhone，但无法建立安全连接。请打开 Wi-Fi，保持手机解锁并点「重试」。")
        case .developerImageUnavailable,.developerImageIncompatible:
            fail("配对已保存。请重新打开「手机控制」并点「重新连接」，检查开发者映像。")
        case .needsPairing,.pairingTimedOut,.pairingRejected,.incorrectPairingCode,.corruptPairingRecord,.peerAuthenticationFailed:
            fail("请重新开始配对，在开发者模式中选择 \(model.pairingHostName) 并批准请求。",pair:true)
        case .decoderFailed,.mediaStalled: fail("请将 iPhone 竖直握持，解锁后重试。")
        default: fail(fallback,settings:settings,pair:pair)
        }
    }
}

private extension View {
    func card() -> some View {
        padding(20).frame(maxWidth:.infinity).background(Color(uiColor:.secondarySystemGroupedBackground),in:RoundedRectangle(cornerRadius:24))
            .shadow(color:.blue.opacity(0.07),radius:16,y:6)
    }
}

private extension PreparationStep {
    var diagnosticStep: SetupJourney.Step {
        switch self {
        case .connecting: .connectingImage
        case .checking: .checkingImage
        case .download: .download
        case .verify: .verify
        case .identifiers: .identifiers
        case .signing: .signing
        case .transfer: .transfer
        case .confirm: .confirm
        case .controls: .controls
        }
    }

    // The last observed phase localizes the failure, not necessarily its root cause.
    var diagnosticFailure: SetupJourney.Reason {
        switch self {
        case .connecting: .phoneUnreachable
        case .checking: .imageCheckFailed
        case .download: .downloadFailed
        case .verify: .verificationFailed
        case .identifiers: .deviceCheckFailed
        case .signing: .signingFailed
        case .transfer: .transferFailed
        case .confirm: .confirmationFailed
        case .controls: .controlsFailed
        }
    }
}

private extension PhoneCheck {
    var diagnosticStep: SetupJourney.Step {
        switch self {
        case .discovery: .locating
        case .connection: .opening
        case .firstFrame: .firstFrame
        case .freshFrame: .freshFrame
        case .touch: .touch
        case .controls: .controlGate
        }
    }

    var failure: SetupJourney.Reason {
        switch self {
        case .discovery: .discoveryStalled
        case .connection: .connectionStalled
        case .firstFrame: .firstFrameStalled
        case .freshFrame: .staleFrame
        case .touch: .touchStalled
        case .controls: .controlsStalled
        }
    }
}
