// SkyPhone 中文版：修改界面文字与本机提示。
import Foundation
import DeviceHubFFI
import DeviceHubCore
import DeviceHubMedia
import NetworkExtension

struct DDIDownloadFailure: Decodable {
    let file, mirror, error: String
    let attempt, duration_ms: Int
    let http_status: Int?
}

enum GlideReconnectError: Error {
    case tunnel, unavailable, choose, pairing, network, busy
}

enum DiscoveryIssue: String, Error {
    case vpnDisconnected, localNetworkDenied, verificationRejected, verificationFailed, browserStopped, noResponse

    var guidance: String {
        switch self {
        case .vpnDisconnected: "本地连接中断。请重试以重新连接 SkyPhone。"
        case .localNetworkDenied: "请在设置中允许 SkyPhone 访问本地网络，返回后重试。"
        case .verificationRejected: "iPhone 拒绝了已保存的配对。请在开发者模式中重新配对。"
        case .verificationFailed: "已发现 iPhone，但未能验证连接。请保持解锁并连接 Wi-Fi 后重试。"
        case .browserStopped: "设备查找已停止。保持 SkyPhone 打开并重试。"
        case .noResponse: "已配对的 iPhone 未响应。请检查 Wi-Fi 和开发者模式后重试。如果已移除配对，请重新配对。"
        }
    }
}

enum HomeReconnect: Equatable {
    case routeChanged, connection, screen, touch

    init(check: PhoneCheck?, routeChanged: Bool) {
        switch check {
        case .firstFrame, .freshFrame: self = .screen
        case .touch, .controls: self = .touch
        default: self = routeChanged ? .routeChanged : .connection
        }
    }

    var title: String {
        switch self {
        case .routeChanged: "VPN 连接已更改"
        case .connection: "手机控制不可用"
        case .screen: "画面未更新"
        case .touch: "触控尚未就绪"
        }
    }

    var detail: String {
        switch self {
        case .routeChanged: "本地连接已断开，请重新连接以检查当前 VPN 是否兼容。"
        case .connection: "请保持 iPhone 解锁。SkyPhone 会检查本地连接并使用已保存的配对。"
        case .screen: "已连接，但未获取新画面。请保持 iPhone 解锁并重新连接。"
        case .touch: "能读取画面，但触控尚未就绪。请解锁 iPhone 后重新连接。"
        }
    }
}

enum PhoneCheck: String {
    case discovery = "正在查找已配对的 iPhone"
    case connection = "正在连接已配对的 iPhone"
    case firstFrame = "等待第一帧画面"
    case freshFrame = "等待新画面"
    case touch = "等待触控就绪"
    case controls = "正在检查屏幕布局和控制"

    var recovery: String {
        switch self {
        case .discovery, .connection:
            "请保持 Wi-Fi 开启，检查本地网络权限，并确认提供本机路由的 VPN 已连接。"
        case .firstFrame, .freshFrame:
            "请保持 iPhone 解锁并点「重试」。若仍失败，请重启 iPhone。稍后才会开始共享屏幕。"
        case .touch, .controls:
            "请解锁 iPhone，确认已开启开发者模式。若仍无响应，请重启 iPhone。"
        }
    }
}

// Exclusive wait time per readiness gate. A gate can recur (e.g. a stale
// frame while waiting for touch). Gates already ready at the poll cost zero.
struct PhoneCheckTiming {
    enum Outcome: String { case success, timeout, rejection, failed, cancelled }
    let start: ContinuousClock.Instant
    private(set) var stage = PhoneCheck.discovery
    private var entered: ContinuousClock.Instant
    private var elapsed: [PhoneCheck: Duration] = [:]

    init(start: ContinuousClock.Instant) {
        self.start = start
        entered = start
    }

    mutating func advance(to next: PhoneCheck, at now: ContinuousClock.Instant) {
        elapsed[stage, default: .zero] += entered.duration(to: now)
        entered = now
        stage = next
    }

    func milliseconds(at end: ContinuousClock.Instant) -> [String: Int] {
        func ms(_ duration: Duration) -> Int {
            let parts = duration.components
            return Int(parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000)
        }
        var times = elapsed
        times[stage, default: .zero] += entered.duration(to: end)
        return [
            "discovery_ms": ms(times[.discovery, default: .zero]),
            "connection_ms": ms(times[.connection, default: .zero]),
            "first_frame_ms": ms(times[.firstFrame, default: .zero]),
            "fresh_frame_ms": ms(times[.freshFrame, default: .zero]),
            "touch_ms": ms(times[.touch, default: .zero]),
            "layout_controls_ms": ms(times[.controls, default: .zero]),
            "total_ms": ms(start.duration(to: end))
        ]
    }
}

// A service missing from the first snapshot can appear after preparation.
// This only selects the consent screen. It never arms an installation.
func offersPhonePreparation(_ failure: DeviceHubError?) -> Bool {
    failure == .developerImageUnavailable || failure == .developerImageIncompatible
}

// These values match phone_ddi::Stage. Only the phase crosses the bridge.
enum PreparationStep: UInt8 {
    case connecting = 0, checking, download, verify, identifiers, signing, transfer, confirm, controls

    var activity: String {
        switch self {
        case .connecting: "正在连接 iPhone"
        case .checking: "正在检查开发者映像"
        case .download: "正在下载开发者映像"
        case .verify: "正在验证下载文件"
        case .identifiers: "正在读取设备信息"
        case .signing: "正在向 Apple 请求签名"
        case .transfer: "正在安装已签名的映像"
        case .confirm: "正在确认安装"
        case .controls: "正在检查屏幕和触控"
        }
    }

    var recovery: String {
        switch self {
        case .connecting:
            "请保持 Wi-Fi 开启、手机解锁，在设置中允许 SkyPhone 访问本地网络后重试。"
        case .checking, .identifiers:
            "请保持 iPhone 解锁、Wi-Fi 开启，确认开发者模式仍然开启后重试。"
        case .download:
            "未能下载全部文件。请换用其他 Wi-Fi 或热点。"
        case .verify:
            "无法验证文件，已停止安装。请切换网络或检查更新。"
        case .signing:
            "无法从 Apple 获取签名，请切换网络或稍后重试。"
        case .transfer, .confirm:
            "请保持 iPhone 解锁并打开 SkyPhone。重试时会先检查映像是否已安装。"
        case .controls:
            "请保持 iPhone 解锁后重试。若控制仍无响应，重启手机再试。"
        }
    }
}

@MainActor extension ProbeModel {
    var pendingPhoneCheck: PhoneCheck? {
        guard hasSession else { return .connection }
        guard let frame = latestFrame else { return .firstFrame }
        guard (0...1.5).contains(-frame.metadata.receivedAt.timeIntervalSinceNow) else { return .freshFrame }
        guard inputReady else { return .touch }
        return phoneReady ? nil : .controls
    }

    var readyToStream: Bool {
        guard phoneReady, let frame = latestFrame else { return false }
        return (0...1.5).contains(-frame.metadata.receivedAt.timeIntervalSinceNow)
    }

    // Called only following an explicit Start. Never start pairing here.
    func restorePhone(confirmSwitch: @MainActor () async -> Bool = { false },
                      onConflict: (@MainActor (ProbeModel) async -> Bool)? = nil,
                      check: (PhoneCheck) -> Void = { _ in }) async throws {
        try Task.checkCancellation()
        if readyToStream { return }
        guard agentRun?.active != true, !pairing else { throw GlideReconnectError.busy }
        // Allow a returning foreground session to deliver its next frame.
        for _ in 0..<10 where closing || hasSession || connecting {
            try await Task.sleep(for:.milliseconds(150))
            if readyToStream { return }
        }
        guard !closing else { throw GlideReconnectError.busy }
        // Stop already closed the transport. Keep the idle paired client.
        if hasSession || connecting || discoveryActive { await stop() }
        try Task.checkCancellation()
        do { try await connectLocalVPN(confirmSwitch:confirmSwitch, onConflict:onConflict) }
        catch is CancellationError { throw CancellationError() }
        catch { try Task.checkCancellation(); throw GlideReconnectError.tunnel }
        try Task.checkCancellation()
        await prepare()
        try Task.checkCancellation()
        guard initialized else { throw GlideReconnectError.network }
        startDiscovery()
        let saved = UserDefaults.standard.string(forKey:"glide.lastPhone")
        for _ in 0..<60 where devices.isEmpty {
            try await Task.sleep(for:.milliseconds(40))
        }
        try Task.checkCancellation()
        guard !devices.isEmpty else { throw GlideReconnectError.pairing }
        let selected: DeviceSummary
        if let saved, let match = devices.first(where:{ $0.id.rawValue == saved }) {
            selected = match
        } else if saved == nil && devices.count == 1 {
            // Upgrade from builds that saved only the connected-once flag.
            selected = devices[0]
        } else {
            throw GlideReconnectError.choose
        }
        do {
            try await waitForPhone(selected, check:check)
        } catch {
            if !closing && (hasSession || connecting) { await stop() }
            throw error
        }
    }

    func waitForPhone(_ selected: DeviceSummary, preparingImage: Bool = false, savedPairing: Bool = true,
                      localRetry: Bool = false, check: (PhoneCheck) -> Void = { _ in },
                      progress: (PreparationStep) -> Void = { _ in }) async throws {
        try Task.checkCancellation()
        // An explicit setup retry after changing radios keeps this route and
        // device. Never start another VPN or reuse a pre-change snapshot.
        if localRetry {
            let prior = await verification(for:selected.id.rawValue)?.1
            try Task.checkCancellation()
            if prior == "rejected" { throw DiscoveryIssue.verificationRejected }
            if prior == "failed" { throw DiscoveryIssue.verificationFailed }
            guard !preparingImage, canStart, !backgrounded, discoveryActive, !localConnection.usingExistingRoute,
                  localConnection.status == .connected else { throw GlideReconnectError.unavailable }
            let snapshot = discoverySnapshots
            try await restartPhoneDiscovery()
            try Task.checkCancellation()
            guard canStart, !backgrounded, !localConnection.usingExistingRoute, localConnection.status == .connected else {
                throw GlideReconnectError.unavailable
            }
            return try await checkPhone(selected, preparingImage:false, savedPairing:savedPairing,
                                        check:check, progress:progress, afterSnapshot:snapshot, localRetry:true)
        }
        do {
            try await checkPhone(selected, preparingImage:preparingImage, savedPairing:savedPairing,
                                 check:check, progress:progress, afterSnapshot:nil)
        } catch DiscoveryIssue.vpnDisconnected {
            try Task.checkCancellation()
            guard !preparingImage, canStart, !backgrounded, !closing, !hasSession, !connecting,
                  lastFailure != .peerAuthenticationFailed, lastFailure != .pairingRejected
            else { throw DiscoveryIssue.vpnDisconnected }
            let beforeRecovery = await verification(for: selected.id.rawValue)?.0 ?? 0
            try Task.checkCancellation()
            guard !backgrounded, canStart else { throw DiscoveryIssue.vpnDisconnected }
            SkyPhoneAnalytics.discovery("vpnRecoveryRequested", restarted:true)
            let connected = try? await localConnection.recoverInterruptedStart()
            try Task.checkCancellation()
            let latest = await verification(for: selected.id.rawValue)
            try Task.checkCancellation()
            if let latest, latest.0 > beforeRecovery {
                if latest.1 == "rejected" { throw DiscoveryIssue.verificationRejected }
                if latest.1 == "failed" { throw DiscoveryIssue.verificationFailed }
            }
            guard connected == true, !backgrounded, !closing, canStart else { throw DiscoveryIssue.vpnDisconnected }
            let snapshot = discoverySnapshots
            try await restartPhoneDiscovery()
            try Task.checkCancellation()
            guard !backgrounded, !closing, canStart else { throw DiscoveryIssue.vpnDisconnected }
            try await checkPhone(selected, preparingImage:false, savedPairing:savedPairing,
                                 check:check, progress:progress, afterSnapshot:snapshot)
            SkyPhoneAnalytics.discovery("vpnRecovered", restarted:true)
        }
    }

    private func checkPhone(_ selected: DeviceSummary, preparingImage: Bool, savedPairing: Bool,
                            check: (PhoneCheck) -> Void, progress: (PreparationStep) -> Void,
                            afterSnapshot: Int?, localRetry: Bool = false) async throws {
        let started = ContinuousClock.now
        var timing = PhoneCheckTiming(start: started)
        var outcome = PhoneCheckTiming.Outcome.failed
        defer {
            if !preparingImage {
                SkyPhoneAnalytics.phoneCheck(timing, outcome: Task.isCancelled ? .cancelled : outcome,
                                             end: ContinuousClock.now)
            }
        }
        var token: UInt64 = 0
        if preparingImage {
            token = selected.id.rawValue.withCString { skyphone_prepare_ddi($0) }
            guard token != 0 else { throw GlideReconnectError.busy }
            progress(.connecting)
            startDiscovery()
        }
        var lastCheck: PhoneCheck?
        func report(_ stage: PhoneCheck?) {
            guard let stage, stage != lastCheck else { return }
            timing.advance(to: stage, at: ContinuousClock.now)
            lastCheck = stage
            check(stage)
        }
        report(.discovery)
        let probe = phoneNetworkProbe()
        defer { probe.stop() }
        let id = selected.id.rawValue
        // On explicit radio retry the replacement browser already discarded
        // its predecessor's checks. Consume even an immediate first result.
        let initialVerification = localRetry ? nil : await verification(for: id)
        // A VPN recovery replaces the browser and clears its old results.
        // A fast result from that new browser must still be consumed on poll one.
        var baseline = afterSnapshot == nil ? (initialVerification?.0 ?? 0) : 0
        var restarted = afterSnapshot != nil
        var verifiedAttempt = false
        var verifying = initialVerification?.1 == "started"
        var verifySnapshot: Int? = localRetry ? afterSnapshot : nil
        var verifiedAfterRestart = false
        func blocked(_ issue: DiscoveryIssue) -> DiscoveryIssue {
            if issue == .verificationRejected { outcome = .rejection }
            SkyPhoneAnalytics.discovery(issue.rawValue, restarted: restarted)
            return issue
        }
        // Never reconnect from the previous browser's cached reachable snapshot.
        var retrySnapshot: Int?
        var retryStage: PhoneCheck?
        // Newly paired devices have also committed M6 before reaching this path.
        // Preserve historical event names for saved first-frame recoveries.
        func retryEvent(_ stage: PhoneCheck, recovered: Bool) -> String {
            let gate = stage == .connection ? "connection" : "firstFrame"
            return (savedPairing ? "" : "newPairing_") + gate + (recovered ? "已恢复" : "SecureRetry")
        }
        var requested = false
        var previous: PreparationStep?
        var buffer = [UInt8]()
        func updateProgress() {
            guard requested, token != 0 else { return }
            if buffer.isEmpty { buffer = [UInt8](repeating:0, count:512) }
            while true {
                let count = buffer.withUnsafeMutableBufferPointer {
                    skyphone_ddi_failure(token, $0.baseAddress, $0.count)
                }
                guard count > 0 else { break }
                if let failure = try? JSONDecoder().decode(DDIDownloadFailure.self, from:Data(buffer.prefix(count))) {
                    SkyPhoneAnalytics.downloadFailed(failure)
                }
            }
            guard let step = PreparationStep(rawValue: skyphone_ddi_stage(token)),
                  step != previous else { return }
            previous = step
            progress(step)
        }
        defer {
            if token != 0 {
                // A failure may arrive between polls. Read it before releasing ownership.
                if !Task.isCancelled { updateProgress() }
                skyphone_finish_ddi(token)
            }
        }
        // Only explicit image preparation gets a separate post-discovery budget.
        let ordinaryDeadline = started.advanced(by: .seconds(10))
        var connectionDeadline = ordinaryDeadline
        var frameRetryBudgetSet = false
        let restartAt = started.advanced(by: .seconds(preparingImage ? 8 : 2))
        var deadline = started.advanced(by: .seconds(preparingImage ? 25 : 5))
        var renewals = 0
        var browserRetryAt: ContinuousClock.Instant?
        var browserRetryUsed = false
        // First try a new browser. If verification stalls again or a known
        // peer loses its secure connection, refresh only SkyPhone's own VPN.
        func renewIfSafe() async throws -> Bool {
            guard afterSnapshot == nil, !preparingImage, renewals < 2,
                  !probe.denied, !localConnection.usingExistingRoute else { return false }
            let renewed = try await localConnection.renewStalledRoute(until:ordinaryDeadline) {
                self.canStart && !self.backgrounded && !self.closing && !self.hasSession &&
                    !self.connecting && self.lastFailure != .peerAuthenticationFailed &&
                    self.lastFailure != .pairingRejected
            }
            try Task.checkCancellation()
            guard renewed else { return false }
            renewals += 1
            SkyPhoneAnalytics.discovery("routeRenewed", restarted:true)
            let latest = await verification(for:id)
            try Task.checkCancellation()
            if let (sequence,status) = latest, sequence > baseline {
                if status == "rejected" { throw blocked(.verificationRejected) }
                if status == "failed" { throw blocked(.verificationFailed) }
                baseline = sequence
            }
            guard canStart, !backgrounded, !closing, !hasSession, !connecting,
                  localConnection.status == .connected, ContinuousClock.now < ordinaryDeadline
            else { throw GlideReconnectError.unavailable }
            deadline = ordinaryDeadline
            return true
        }
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if requested {
                updateProgress()
                // A closed session is no longer waiting for connection. Preserve
                // the last observed gate so the failure can be attributed to it.
                if hasSession || (!preparingImage && connecting) { report(pendingPhoneCheck) }
            }
            if requested && readyToStream {
                if let retryStage { SkyPhoneAnalytics.discovery(retryEvent(retryStage, recovered: true), restarted: true) }
                if browserRetryUsed { SkyPhoneAnalytics.discovery(localRetry ? "radioRetryReady" : "browserRetryReady", restarted:true) }
                if renewals > 0 { SkyPhoneAnalytics.discovery("routeRecovered", restarted:true) }
                outcome = .success
                UserDefaults.standard.set(selected.id.rawValue,forKey:"glide.lastPhone")
                UserDefaults.standard.set(true,forKey:"glide.connectedOnce")
                return
            }
            if !requested, !backgrounded {
                // Consume a native result before trusting a cached reachable
                // snapshot. Only explicitly retryable transport failures qualify.
                let result = await verification(for: id)
                try Task.checkCancellation()
                if localRetry && localConnection.usingExistingRoute { throw GlideReconnectError.unavailable }
                guard ContinuousClock.now < deadline else { break }
                if let (sequence, status) = result, sequence > baseline {
                    baseline = sequence
                    verifying = status == "started"
                    if localRetry && verifying { verifiedAfterRestart = false }
                    if status == "rejected" { throw blocked(.verificationRejected) }
                    if status == "succeeded" {
                        verifiedAttempt = false
                        browserRetryAt = nil
                        verifiedAfterRestart = true
                    } else if status == "failed" {
                        // A native protocol or identity check failed closed.
                        throw blocked(.verificationFailed)
                    } else if ["transport", "timeout", "unreachable"].contains(status) {
                        verifiedAttempt = true
                        verifiedAfterRestart = false
                        guard retrySnapshot == nil,
                              canStart, !backgrounded else { throw blocked(.verificationFailed) }
                        if probe.denied { throw blocked(.localNetworkDenied) }
                        if localConnection.status != .connected { throw blocked(.vpnDisconnected) }
                        // Prepare can race radio restoration. Before arming the image,
                        // require fresh evidence for this phone and allow one browser
                        // restart within the existing discovery budget. Never renew VPN.
                        if preparingImage && verifySnapshot == nil {
                            guard !restarted else { throw blocked(.verificationFailed) }
                            restarted = true
                            verifySnapshot = discoverySnapshots
                        }
                        if verifySnapshot != nil {
                            // A shared route or an additional tunnel can make renewal unsafe.
                            // Give the peer one settling interval, still consuming native
                            // results so a rejection or success supersedes the pending retry.
                            guard !browserRetryUsed else { throw blocked(.verificationFailed) }
                            if browserRetryAt == nil, try await !renewIfSafe() {
                                try Task.checkCancellation()
                                let retryAt = ContinuousClock.now.advanced(by: .milliseconds(800))
                                // An explicit radio change can race the first verification.
                                // Reuse the settling interval without renewing the VPN or
                                // extending this retry's original five-second discovery budget.
                                guard afterSnapshot == nil || localRetry, renewals == 0,
                                      retryAt.advanced(by: .seconds(2)) < (preparingImage || localRetry ? deadline : ordinaryDeadline)
                                else { throw blocked(.verificationFailed) }
                                browserRetryAt = retryAt
                                if !preparingImage && !localRetry { deadline = ordinaryDeadline }
                                SkyPhoneAnalytics.discovery(localRetry ? "radioRetryPending" : "browserRetryPending", restarted:true)
                                continue
                            }
                        }
                        if browserRetryAt == nil {
                            restarted = true
                            verifySnapshot = discoverySnapshots
                            SkyPhoneAnalytics.discovery("verifyRetry_" + status, restarted: true)
                            // A late failure gets a short fresh verification window.
                            // The overall ten-second deadline still covers connection.
                            deadline = min(ordinaryDeadline, max(deadline, ContinuousClock.now.advanced(by: .seconds(3))))
                            try await restartPhoneDiscovery()
                            continue
                        }
                    }
                }
                if probe.denied { throw blocked(.localNetworkDenied) }
                if retrySnapshot != nil || verifySnapshot != nil {
                    if localConnection.status != .connected { throw blocked(.vpnDisconnected) }
                    guard !backgrounded else { throw GlideReconnectError.unavailable }
                }
            }
            if let retryAt = browserRetryAt, !verifying, ContinuousClock.now >= retryAt {
                guard !backgrounded, canStart, discoveryActive,
                      lastFailure != .peerAuthenticationFailed, lastFailure != .pairingRejected
                else { throw blocked(.verificationFailed) }
                browserRetryAt = nil
                browserRetryUsed = true
                verifySnapshot = discoverySnapshots
                SkyPhoneAnalytics.discovery(localRetry ? "radioRetry" : "browserRetry", restarted:true)
                try await restartPhoneDiscovery()
                continue
            }
            if !requested, !backgrounded, !verifying, canStart, discoveryActive,
               afterSnapshot.map({ discoverySnapshots > $0 }) ?? true,
               verifySnapshot.map({ verifiedAfterRestart && discoverySnapshots > $0 }) ?? true,
               retrySnapshot.map({ discoverySnapshots > $0 }) ?? true,
               let target = devices.first(where:{ $0.id == selected.id && $0.reachability == .reachable }) {
                if preparingImage && !skyphone_arm_ddi(token) { throw GlideReconnectError.busy }
                report(.connection)
                connect(to:target)
                requested = true
                probe.stop()
                deadline = preparingImage ? ContinuousClock.now.advanced(by: .seconds(270)) : connectionDeadline
                if restarted && retrySnapshot == nil && afterSnapshot == nil {
                    SkyPhoneAnalytics.discovery(verifySnapshot == nil ? "rediscovered" : "verifyRecovered", restarted: true)
                }
            }
            if !requested, !backgrounded {
                // Avoid interrupting a live Pair Verify exchange at the generic two-second mark.
                if !restarted, canStart, !discoveryActive || (!verifying && ContinuousClock.now >= restartAt) {
                    restarted = true
                    SkyPhoneAnalytics.discovery("restart", restarted: true)
                    try await restartPhoneDiscovery()
                }
            }
            if requested && !connecting && !hasSession {
                if lastFailure == .peerAuthenticationFailed || lastFailure == .pairingRejected {
                    throw blocked(.verificationRejected)
                }
                // A secure transport failure can arrive during connect or before
                // the first frame, even immediately after a save. Wait for teardown to
                // finish, then rebuild discovery once, retaining the same ID,
                // vault and bounded retry window. Never retry an auth rejection.
                guard !preparingImage, let failedStage = lastCheck,
                      failedStage == .connection || failedStage == .firstFrame,
                      lastFailure == .secureConnectionFailed,
                      !backgrounded, localConnection.status == .connected else {
                    throw GlideReconnectError.unavailable
                }
                // A late first-frame failure can spend the rest of the check
                // disconnecting. Include teardown in one five-second window.
                // Never extend a silent stall, discovery or a second retry.
                if failedStage == .firstFrame, retrySnapshot == nil, !frameRetryBudgetSet,
                   afterSnapshot == nil, discoveryActive, !probe.denied {
                    frameRetryBudgetSet = true
                    connectionDeadline = max(ordinaryDeadline, min(started.advanced(by: .seconds(15)),
                        ContinuousClock.now.advanced(by: .seconds(5))))
                    deadline = connectionDeadline
                }
                if !closing {
                    if let (sequence, result) = await verification(for: id), sequence > baseline {
                        if result == "rejected" { throw blocked(.verificationRejected) }
                        if result == "failed" { throw blocked(.verificationFailed) }
                        baseline = sequence
                    }
                    try Task.checkCancellation()
                    guard canStart, !backgrounded, discoveryActive, ContinuousClock.now < deadline else {
                        throw GlideReconnectError.unavailable
                    }
                    let renewed = try await renewIfSafe()
                    // A successful discovery retry is distinct from a lost
                    // session. Reverify on shared routes without cycling the VPN.
                    let freshFrameRetry = failedStage == .firstFrame && frameRetryBudgetSet &&
                        retrySnapshot == nil && (verifySnapshot != nil || connectionDeadline > ordinaryDeadline)
                    guard renewed || freshFrameRetry || (retrySnapshot == nil && verifySnapshot == nil) else {
                        throw GlideReconnectError.unavailable
                    }
                    if renewed || freshFrameRetry {
                        deadline = connectionDeadline
                        verifySnapshot = discoverySnapshots
                        verifiedAfterRestart = false
                    }
                    retryStage = failedStage
                    SkyPhoneAnalytics.discovery(retryEvent(failedStage, recovered: false), restarted: true)
                    restarted = true
                    retrySnapshot = discoverySnapshots
                    requested = false
                    verifiedAttempt = false
                    report(.discovery)
                    try await restartPhoneDiscovery()
                    continue
                }
            }
            if requested && readyToStream { continue }
            try await Task.sleep(for: min(.milliseconds(40), max(.zero, ContinuousClock.now.duration(to: deadline))))
        }
        try Task.checkCancellation()
        outcome = .timeout
        if !requested {
            if probe.denied { throw blocked(.localNetworkDenied) }
            if localConnection.status != .connected { throw blocked(.vpnDisconnected) }
            if verifiedAttempt { throw blocked(.verificationFailed) }
            throw blocked(discoveryActive ? .noResponse : .browserStopped)
        }
        throw GlideReconnectError.unavailable
    }
}
