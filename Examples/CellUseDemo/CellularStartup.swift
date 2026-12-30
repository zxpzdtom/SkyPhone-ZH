// SkyPhone 中文版：修改界面文字与本机提示。
import Network
import SwiftUI

// Only an explicit user retry can start local control. Path changes never
// start sharing, reconnect, or alter the owner's radio settings.
enum CellularStartup: Equatable {
    case pause, resume

    static let pauseTitle = "开启飞行模式"
    static let pauseSteps = "在控制中心打开飞行模式，并保持 Wi-Fi 关闭。离线时返回这里，点「重试连接」。"
    static let pauseNote = "飞行模式会中断通话。也可以改为关闭蜂窝数据，或连接 Wi-Fi。"
    static let restoreHint = "如果仍未联网，请关闭飞行模式或开启蜂窝数据。"

    func guidance(wifi: Bool) -> (title: String, steps: String, note: String?) {
        switch self {
        case .pause where wifi:
            return ("通过 Wi-Fi 重试", "点「重试连接」，通过 Wi-Fi 检查手机控制功能。", nil)
        case .pause:
            return (CellularStartup.pauseTitle, CellularStartup.pauseSteps, CellularStartup.pauseNote)
        case .resume:
            let steps = wifi ? "准备好后，点「开始共享」。"
                : "若仍处于离线状态，请关闭飞行模式或开启蜂窝数据。联网后点「开始共享」。"
            return ("手机控制已就绪", steps, "开始会话后，你的麦克风声音和整个屏幕（包括可见通知）将共享给 OpenAI。")
        }
    }

    enum Path: Equatable {
        case wifi, cellular, offline, unknown

        init(wifi: Bool?, cellular: Bool?) {
            if wifi == true { self = .wifi }
            else if wifi == false, let cellular { self = cellular ? .cellular : .offline }
            else { self = .unknown }
        }

        // A default path can be the local tunnel even without internet.
        // Probe the two underlying interfaces only on the recovery path.
        static func sample() async -> Self {
            let wifi = NWPathMonitor(requiredInterfaceType: .wifi)
            let cell = NWPathMonitor(requiredInterfaceType: .cellular)
            let (stream, sink) = AsyncStream<(Bool, NWPath.Status)>.makeStream()
            wifi.pathUpdateHandler = { sink.yield((true, $0.status)) }
            cell.pathUpdateHandler = { sink.yield((false, $0.status)) }
            let queue = DispatchQueue(label: "skyphone.startup.interfaces")
            wifi.start(queue: queue)
            cell.start(queue: queue)
            let limit = Task {
                try await Task.sleep(for: .seconds(2))
                sink.finish()
            }
            defer { limit.cancel(); wifi.cancel(); cell.cancel(); sink.finish() }
            var w: NWPath.Status?, c: NWPath.Status?
            for await (isWiFi, status) in stream {
                if isWiFi { w = status } else { c = status }
                if let w, let c {
                    func available(_ value: NWPath.Status) -> Bool? {
                        value == .satisfied ? true : value == .unsatisfied ? false : nil
                    }
                    return Self(wifi: available(w), cellular: available(c))
                }
            }
            return .unknown
        }
    }

    static func eligible(_ status: String?) -> Bool {
        status == "unreachable" || status == "transport" || status == "timeout"
    }

    func accepts(_ path: Path) -> Bool {
        switch self {
        case .pause: path == .offline || path == .wifi
        case .resume: path == .cellular || path == .wifi
        }
    }
}

// The default path may describe a tunnel. Never infer connectivity
// from it alone, schedule a retry or modify a network profile.
struct RouteObservation {
    enum Hint: Equatable { case original, checking, waiting, retry }
    enum Default: Sendable, CaseIterable { case unknown, cellularOnly, wifi, other }
    private(set) var scoped = false
    private(set) var route = Default.unknown
    private var since: Double?
    mutating func update(wifi: Bool? = nil, path: Default? = nil, at now: Double) {
        if let wifi {
            if wifi && !scoped { since = now }
            scoped = wifi
            if !wifi { since = nil }
        }
        if let path { route = path }
    }
    func hint(at now: Double, recovering: Bool = true) -> Hint {
        guard recovering, scoped, let since else { return .original }
        switch route {
        case .wifi: return .retry
        case .cellularOnly: return now - since < 8 ? .checking : .waiting
        case .unknown, .other: return now - since < 1 ? .checking : .waiting
        }
    }
    // After an initial bounded pause, allow explicit retry even if default path
    // never confirms, but without claiming Wi-Fi is ready.
    func canTap(at now: Double, recovering: Bool = true) -> Bool {
        hint(at:now,recovering:recovering) != .checking
    }
}

struct CellularStartupView: View {
    let step: CellularStartup
    let working: Bool
    let message: String
    let cancel: () -> Void
    let proceed: (Bool) -> Void
    @Environment(\.scenePhase) private var phase
    @State private var route = RouteObservation()
    @State private var observedAt = 0.0
    private var hint: RouteObservation.Hint { route.hint(at:observedAt,recovering:!ready) }
    private var wifi: Bool { ready ? route.scoped : hint == .retry }
    private var joining: Bool { hint == .checking || hint == .waiting }
    private var ready: Bool { step == .resume }

    var body: some View {
        let guidance = step.guidance(wifi: wifi)
        NavigationStack {
            GeometryReader { geo in
                ScrollView {
                    VStack(spacing: 16) {
                        Spacer(minLength: 16)
                        Image("LaunchBloom").resizable().frame(width:126,height:126)
                            .overlay(alignment:.bottomTrailing) {
                                Image(systemName:ready ? "checkmark.circle.fill" : "antenna.radiowaves.left.and.right")
                                    .font(.title2.bold()).foregroundStyle(ready ? Color.green : Color.blue)
                                    .padding(9).background(.white,in:Circle())
                            }.accessibilityHidden(true)
                        Text(joining ? "等待连接 Wi-Fi" : guidance.title)
                            .font(.title2.bold()).accessibilityAddTraits(.isHeader)
                        Text(joining ? "等 Wi-Fi 图标出现后，点「重试连接」。" : guidance.steps)
                        if !message.isEmpty && !joining && !(wifi && !ready) {
                            Text(message).font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer(minLength:16)
                        if !joining, let note = guidance.note {
                            Text(note).font(.footnote).foregroundStyle(.secondary)
                        }
                        Button(action: { proceed(hint == .waiting && route.route == .cellularOnly) }) {
                            Text(working ? "正在检查…" : ready ? "开始共享" : "重试连接")
                                .font(.headline).frame(maxWidth:.infinity,minHeight:44)
                        }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).disabled(working || !route.canTap(at: observedAt, recovering: !ready))
                    }.multilineTextAlignment(.center).padding(22)
                        .frame(maxWidth:420).frame(maxWidth:.infinity,minHeight:geo.size.height)
                }.scrollBounceBehavior(.basedOnSize)
            }
            .background(LinearGradient(colors:[Color(red:0.87,green:0.93,blue:1),.white],startPoint:.top,endPoint:.bottom).ignoresSafeArea())
            .task(id: phase) {
                guard !Task.isCancelled else { return }
                route = RouteObservation()
                guard phase == .active else { return }
                await RouteObservation.monitor { value, now in
                    route = value
                    observedAt = now
                }
            }
            .navigationTitle("手机控制").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement:.cancellationAction) { Button("取消",action:cancel) } }
        }
    }
}

extension RouteObservation {
    @MainActor static func monitor(_ update: (RouteObservation, Double) -> Void) async {
        var route = RouteObservation()
        enum Event: Sendable { case scoped(Bool), network(RouteObservation.Default), tick }
        let wifiMonitor = NWPathMonitor(requiredInterfaceType:.wifi)
        let network = NWPathMonitor()
        let (events, sink) = AsyncStream<Event>.makeStream()
        wifiMonitor.pathUpdateHandler = { sink.yield(.scoped($0.status == .satisfied)) }
        network.pathUpdateHandler = { path in
            let cell = path.usesInterfaceType(.cellular) && !path.usesInterfaceType(.other)
            let value: RouteObservation.Default = path.status != .satisfied ? .unknown :
                path.usesInterfaceType(.wifi) ? .wifi : cell ? .cellularOnly : .other
            sink.yield(.network(value))
        }
        wifiMonitor.start(queue:.main)
        network.start(queue:.main)
        var timer: Task<Void,Never>?
        defer { timer?.cancel(); wifiMonitor.cancel(); network.cancel(); sink.finish() }
        for await event in events {
            guard !Task.isCancelled else { return }
            let now = ProcessInfo.processInfo.systemUptime
            switch event {
            case .network(let value): route.update(path:value,at:now)
            case .scoped(let value):
                if value != route.scoped {
                    timer?.cancel()
                    if value {
                        timer = Task {
                            for delay in [1,7] {
                                do { try await Task.sleep(for:.seconds(delay)) } catch { return }
                                sink.yield(.tick)
                            }
                        }
                    }
                }
                route.update(wifi:value,at:now)
            case .tick: break
            }
            update(route, now)
        }
    }
}
