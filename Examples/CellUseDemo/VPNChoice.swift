// SkyPhone 中文版：修改界面文字与本机提示。
import SwiftUI

/// One request per visible screen. Dismissal, backgrounding and caller
/// cancellation all preserve the current connection.
@MainActor @Observable
final class VPNChoice {
    enum Source: String { case setup, session, tap }
    private let source: Source
    init(_ source: Source) { self.source = source }

    enum Answer { case cancel, proceed, disconnect }
    private(set) var presented = false
    private(set) var recovery: (model: ProbeModel, generation: UInt64)?
    @ObservationIgnored private var answer: AsyncStream<Answer>.Continuation?

    func confirm() async -> Bool {
        await ask(recovering: nil) == .proceed
    }

    func recover(_ model: ProbeModel) async -> Bool {
        let generation = model.localConnection.manualStartGeneration
        let result = await ask(recovering: model)
        guard !Task.isCancelled, model.ownsVPN(generation) else { return false }
        if result == .disconnect {
            model.clearVPNWarning()
            model.localConnection.disconnect()
        }
        return result == .proceed
    }

    private func ask(recovering model: ProbeModel?) async -> Answer {
        guard !presented, !Task.isCancelled else { return .cancel }
        let (stream, sink) = AsyncStream<Answer>.makeStream()
        answer = sink
        recovery = model.map { ($0, $0.localConnection.manualStartGeneration) }
        presented = true
        SkyPhoneAnalytics.vpnChoice(model == nil ? "shown" : "recovery_shown", source: source.rawValue)
        defer {
            answer = nil
            presented = false
            recovery = nil
            sink.finish()
        }
        for await result in stream {
            guard !Task.isCancelled else { return .cancel }
            let outcome: String
            switch result {
            case .cancel: outcome = model == nil ? "keep" : "recovery_cancel"
            case .proceed: outcome = model == nil ? "switch" : "recovery_continue"
            case .disconnect: outcome = "recovery_disconnect"
            }
            SkyPhoneAnalytics.vpnChoice(outcome, source: source.rawValue)
            return result
        }
        return .cancel
    }

    func resolve(_ result: Answer) {
        answer?.yield(result)
        answer?.finish()
        answer = nil
    }
}

extension View {
    /// Replace only the contents of the enclosing navigation stack. Keep the
    /// owning view and its connection task alive until the decision returns.
    func inlineVPNChoice(_ choice: VPNChoice, offerDownload: Bool = false) -> some View {
        modifier(InlineVPNChoice(choice: choice, offerDownload: offerDownload))
    }
}

private struct InlineVPNChoice: ViewModifier {
    let choice: VPNChoice
    let offerDownload: Bool
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        ZStack {
            if choice.presented {
                VPNChoiceScreen(choice: choice, offerDownload: offerDownload)
            } else {
                content
            }
        }
        .onChange(of: phase) { _, next in
            if next == .background { choice.resolve(.cancel) }
        }
        .onDisappear { choice.resolve(.cancel) }
    }
}

struct VPNChoiceScreen: View {
    let choice: VPNChoice
    let offerDownload: Bool
    @Environment(\.scenePhase) private var phase

    var body: some View {
        if let recovery = choice.recovery {
            // Observe the warning here so clearing it revalidates the route
            // before showing success. The tunnel controller isn't observable.
            let conflict = recovery.model.possibleVPNConflict
            if recovery.model.ownsVPN(recovery.generation) {
                VPNRecoveryScreen(model: recovery.model, conflict: conflict) { result in
                    choice.resolve(phase == .active ? result : .cancel)
                }
            } else {
                // A recheck can clear the warning because the route went away.
                // That isn't evidence of a successful recovery.
                ProgressView().task { choice.resolve(.cancel) }
            }
        } else {
            VPNConflictScreen(offerDownload: offerDownload) { allow in
                choice.resolve(allow && phase == .active ? .proceed : .cancel)
            }
        }
    }
}

private struct VPNRecoveryScreen: View {
    let model: ProbeModel
    let conflict: Bool
    let finish: (VPNChoice.Answer) -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                Image(systemName: conflict ? "network.slash" : "checkmark.circle.fill")
                    .font(.system(size: 44)).foregroundStyle(.tint).accessibilityHidden(true)
                Text(conflict ? "无法连接 ChatGPT" : "已恢复与 ChatGPT 的连接")
                    .font(.title.bold()).multilineTextAlignment(.center).accessibilityAddTraits(.isHeader)
                if conflict {
                    Text("连接 SkyPhone 前可以访问 ChatGPT，请切换网络后再检查。")
                        .multilineTextAlignment(.center)
                    Button { model.checkVPNReachability() } label: {
                        Text(model.checkingVPN ? "正在检查…" : "重新检查")
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }.buttonStyle(.borderedProminent).disabled(model.checkingVPN)
                    VStack(alignment: .leading, spacing: 12) {
                        Text("需要保留原来的 VPN？").font(.headline)
                        Text("请先断开 SkyPhone 的 VPN，在原应用重连常用 VPN 后返回重试。")
                        VPNRecoveryActions(model: model, showCheckAgain: false) { finish(.disconnect) }
                        DisclosureGroup("如何使用自己的 VPN") {
                            VPNProviderHelp().padding(.top, 12)
                        }
                    }.padding(18).background(.background, in: RoundedRectangle(cornerRadius: 20))
                    Button("仍要继续") { finish(.proceed) }
                        .disabled(model.checkingVPN).frame(minHeight: 44)
                } else {
                    Button("继续") { finish(.proceed) }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                }
            }.padding(24).frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("连接").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消", role: .cancel) { finish(.cancel) }
            }
        }
    }
}

private struct VPNProviderHelp: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("若 VPN 能将 10.7.0.1 路由回这台 iPhone，SkyPhone 就能使用它。更改后请重连 VPN，再回到 SkyPhone 重试。")
            Text("小火箭（Shadowrocket）").font(.headline)
            Text("在小火箭「设置 → 其它」中开启「包含路由 10.7.0.1/32」，再断开并重新连接。")
            Text("找不到开关时，请先保留原有 VPN。实测 2.2.93 有此开关。请勿改动「排除路由」。")
                .accessibilityIdentifier("vpnMissingRouteHelp")
            Text("自定义配置").font(.headline)
            Text("只编辑自己管理的配置。支持情况因应用和版本而异。")
            Text("在 sing-box 1.12 或更高版本中，将下列内容加到 tun 入站配置。")
            Text(verbatim: #""loopback_address": ["10.7.0.1"]"#).font(.footnote.monospaced()).textSelection(.enabled)
            Text("在 Clash Mi 或其他兼容 mihomo 的应用中，将下列内容加到 tun 下。")
            Text(verbatim: "loopback-address: [10.7.0.1]").font(.footnote.monospaced()).textSelection(.enabled)
            Text("使用 Surge 时请向服务商确认是否支持回环。近期版本已不支持旧的 reflect 规则。")
        }
    }
}

struct DownloadConnectionCheck: View {
    @State private var checking = false
    @State private var reachable: Bool?

    var body: some View {
        VStack(spacing: 4) {
            if checking {
                ProgressView("正在检查下载连接…")
                    .frame(minHeight: 44)
            } else {
                Button("检查下载连接") { checking = true }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("checkDownloadConnection")
                if let reachable {
                    Label(reachable ? "已连接下载服务器。" : "无法连接下载服务器，请切换网络或 VPN。",
                          systemImage: reachable ? "checkmark.circle" : "exclamationmark.circle")
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .task(id: checking) {
            guard checking else { return }
            let result = await DDIPrefetch.checkConnection()
            guard !Task.isCancelled else { return }
            reachable = result
            checking = false
        }
    }
}

private struct VPNConflictScreen: View {
    @Environment(\.colorScheme) private var colorScheme
    let offerDownload: Bool
    let finish: (Bool) -> Void
    @State private var cached = false
    @State private var showingHelp = false
    @State private var downloading = false
    @State private var failed = false
    @Environment(\.scenePhase) private var phase

    private var needsFiles: Bool { offerDownload && !cached }
    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                if showingHelp {
                    VStack(alignment: .leading, spacing: 16) {
                        Button("返回") { showingHelp = false }
                            .accessibilityIdentifier("vpnChoiceBack")
                            .frame(minHeight: 44)
                        Text("使用自己的 VPN")
                            .font(.title2.bold()).accessibilityAddTraits(.isHeader)
                        Text("无法通过当前 VPN 连接此设备。若工作或 ChatGPT 需要当前 VPN，请点「取消」保留连接。")
                        if needsFiles {
                            Text("切换 VPN 前会从 GitHub 或 jsDelivr 下载最多 21 MB 的设置文件。")
                                .font(.subheadline).foregroundStyle(.secondary)
                            DownloadConnectionCheck()
                        }
                        VPNProviderHelp()
                        Link("在 App Store 查看小火箭", destination: URL(string: "https://apps.apple.com/app/id932747118")!)
                            .frame(minHeight: 44)
                            .accessibilityIdentifier("vpnShadowrocketStore")
                        Text("可选的付费应用，代理服务另购。")
                            .font(.subheadline).foregroundStyle(.secondary)
                        Text("只需要为 ChatGPT 配置代理？").font(.headline)
                        Text("若手机控制正常但无法连接 ChatGPT，可使用自己的 Trojan 服务器（TCP over TLS）。打开「设置 → 高级 → 自动代理」，此功能默认关闭。")
                        Text("代理仅用于账号请求和建立会话，浏览器登录和语音仍走原来的连接。手机控制仍需可用的本机路由。")
                            .font(.subheadline).foregroundStyle(.secondary)
                        Link("VPN 设置与已测试的配置", destination: URL(string: "https://skyphone.anandxyz.chatgpt.site/#vpn")!)
                            .frame(minHeight: 44)
                            .accessibilityIdentifier("vpnSetupFAQ")
                    }
                } else {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 36, weight: .medium))
                        .foregroundStyle(.white).frame(width: 86, height: 86)
                        .background(LinearGradient(colors: [.cyan, .blue, .indigo],
                            startPoint: .topLeading, endPoint: .bottomTrailing), in: Circle())
                        .shadow(color: .blue.opacity(0.2), radius: 14, y: 7).accessibilityHidden(true)
                    VStack(spacing: 10) {
                        Text("连接 SkyPhone").font(.title.bold()).tracking(-0.6)
                            .accessibilityAddTraits(.isHeader)
                        Text("SkyPhone 通过本机 VPN 控制这台 iPhone。")
                            .foregroundStyle(.secondary)
                    }.multilineTextAlignment(.center)
                    if downloading {
                        ProgressView("正在下载并检查设置文件…")
                        Text("文件准备好之前，当前 VPN 会保留连接。")
                    } else {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: "info.circle").foregroundStyle(.blue).accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 8) {
                                Text("可能已有 VPN 正在使用").font(.headline)
                                Text("切换到 SkyPhone 可能会断开原有 VPN，影响 ChatGPT 或工作网络。")
                            }
                        }
                        .padding(20).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24))
                        if failed {
                            Text("下载失败，当前 VPN 未变。请重试，或先切换再下载。")
                            DownloadConnectionCheck()
                        }
                    }
                }
            }.padding(.horizontal, 24).padding(.vertical, 20).frame(maxWidth: .infinity)
        }
        .id(showingHelp)
        .background(LinearGradient(
            colors: [colorScheme == .dark ? Color.blue.opacity(0.15) : Color(red: 0.9, green: 0.95, blue: 1),
                     Color(uiColor: .systemBackground)], startPoint: .top, endPoint: .bottom
        ).ignoresSafeArea())
        .safeAreaInset(edge: .bottom) {
            if !downloading && !showingHelp {
                VStack(spacing: 8) {
                    Button {
                        if needsFiles { downloading = true }
                        else { finish(true) }
                    } label: {
                        Text(failed ? "重新下载" : "连接并继续")
                            .font(.headline).frame(maxWidth: .infinity, minHeight: 56)
                            .foregroundStyle(.white)
                            .background(Color(red: 0.14, green: 0.35, blue: 0.88), in: RoundedRectangle(cornerRadius: 20))
                    }
                    if failed {
                        Button("先切换，稍后下载") { finish(true) }.frame(minHeight: 44)
                    }
                    Button { showingHelp = true } label: {
                        HStack {
                            Text("保留我当前的 VPN")
                            Image(systemName: "chevron.right").accessibilityHidden(true)
                        }.frame(minHeight: 44)
                    }
                }.padding(.horizontal, 24).padding(.vertical, 12)
            }
        }
        .navigationTitle("手机设置").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消", role: .cancel) { finish(false) }
                    .accessibilityIdentifier("vpnChoiceCancel")
            }
        }
        .task {
            if offerDownload { cached = await DDIPrefetch.isCached() }
        }
        .task(id: downloading) {
            guard downloading else { return }
            SkyPhoneAnalytics.prefetch("started")
            do {
                try await DDIPrefetch.fetch()
                try Task.checkCancellation()
                SkyPhoneAnalytics.prefetch("verified")
                finish(phase == .active)
            } catch {
                guard !Task.isCancelled else { return }
                SkyPhoneAnalytics.prefetch("failed")
                failed = true
                downloading = false
            }
        }
    }
}

struct VPNRecoveryActions: View {
    let model: ProbeModel
    var showCheckAgain = true
    let disconnect: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if showCheckAgain {
                Button { model.checkVPNReachability() } label: {
                    Label(model.checkingVPN ? "正在检查…" : "重新检查", systemImage:"arrow.clockwise")
                        .frame(minHeight:44)
                }.disabled(model.checkingVPN)
            }
            Button("断开 SkyPhone VPN", role:.destructive) {
                guard !model.localConnection.usingExistingRoute else {
                    model.clearVPNWarning()
                    return
                }
                disconnect()
            }.frame(minHeight:44)
        }.font(.subheadline.weight(.semibold))
    }
}
