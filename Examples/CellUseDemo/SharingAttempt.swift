// SkyPhone 中文版：修改界面文字与本机提示。
import Foundation

// Each picker presentation owns a new instance. Ending it is irreversible.
struct SharingAttempt {
    enum Phase { case selecting, starting, running, ended }
    private(set) var phase = Phase.selecting
    private(set) var hasFrame = false
    private(set) var sawFrame = false
    private var lastSample = -Double.infinity
    private var selectedAt: Double?
    private let openedAt: Double
    init(now: Double) { openedAt = now }
    mutating func select(now: Double) -> Bool {
        guard phase == .selecting else { return false }
        phase = .starting
        selectedAt = now
        return true
    }
    mutating func start() -> Bool {
        guard phase == .starting else { return false }
        phase = .running
        return true
    }
    enum Sample { case ignored, interrupted, waiting, complete }
    // Delivery crosses an actor boundary. Never let a queued image reopen a newer gap.
    mutating func observe(complete: Bool, at stamp: Double) -> Sample {
        guard phase == .starting || phase == .running, stamp > lastSample else { return .ignored }
        lastSample = stamp
        let wasReady = hasFrame
        hasFrame = complete
        if complete { sawFrame = true; return .complete }
        return wasReady ? .interrupted : .waiting
    }
    func ready(active: Bool, capturing: Bool) -> Bool {
        phase == .running && hasFrame && active && capturing
    }
    func expired(now: Double) -> Bool {
        if phase == .ended { return false }
        if let selectedAt { return now-selectedAt >= 20 }
        return now-openedAt >= 180
    }
    // The system panel can make the app inactive without backgrounding it.
    // Wait for both foreground signals before handing off to voice.
    enum Startup: Equatable { case wait, connect, finish(GlideReport.End) }
    func startup(now: Double, active: Bool, backgrounded: Bool, capturing: Bool) -> Startup {
        guard phase != .ended else { return .wait }
        if backgrounded { return .finish(.sharingBackgrounded) }
        if ready(active: active, capturing: capturing) { return .connect }
        guard expired(now: now) else { return .wait }
        if phase == .selecting { return .finish(.sharingPickerTimeout) }
        if !sawFrame { return .finish(.sharingFirstFrameTimeout) }
        if !active { return .finish(.sharingPanelTimeout) }
        return .finish(.sharingInterrupted)
    }

    mutating func end() -> Bool {
        guard phase != .ended else { return false }
        phase = .ended
        hasFrame = false
        return true
    }
}

// One main-actor delivery at a time. Preserve an interruption even if a
// newer complete frame arrives before the consumer can drain the queue.
struct SharingMailbox<Image: Sendable>: Sendable {
    private var scheduled = false
    private var gap: Date?
    private var frame: (Image, Date)?
    private var ended = false

    mutating func offer(_ image: Image?, at stamp: Date, stopped: Bool = false) -> Bool {
        guard !ended else { return false }
        ended = stopped
        if let image, !stopped {
            frame = (image, stamp)
        } else {
            frame = nil
            gap = stamp
        }
        defer { scheduled = true }
        return !scheduled
    }

    mutating func take() -> (gap: Date?, frame: (Image, Date)?, stopped: Bool) {
        defer { gap = nil; frame = nil; scheduled = false }
        return (gap, frame, ended)
    }
}

extension GlideReport.End {
    var sharingMessage: String {
        switch self {
        case .sharingBackgrounded:
            "共享中断。请点「开始共享」，保持应用打开直到显示「正在聆听」。"
        case .sharingPanelTimeout:
            "请先收起共享面板，再点「开始共享」。倒数结束后，立即点面板外的空白处。"
        case .sharingFirstFrameTimeout:
            "未收到屏幕画面。请收起面板并点「开始共享」重试。"
        case .sharingCancelled:
            "已取消共享，准备好后点「开始共享」。"
        case .sharingStopped:
            "共享已结束。请收起面板，再点「开始共享」重试。"
        default:
            "屏幕共享不可用。请收起面板，再点「开始共享」重试。"
        }
    }
}
