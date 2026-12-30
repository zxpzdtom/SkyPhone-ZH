// SkyPhone 中文版：修改界面文字与本机提示。
import AVFoundation
import NaturalLanguage
import Observation
import SkyVoice
import SwiftUI

/// iPhone synthesis is local. Azure is opt-in, with a user-supplied Speech key.
@MainActor @Observable final class SpokenReplies {
    private static let key = "glide.speakReplies"
    private let folder = URL.applicationSupportDirectory.appending(path: "SkyPhoneVoice/v1")
    private(set) var enabled = UserDefaults.standard.bool(forKey: key)
    private(set) var playing = false
    private(set) var speakerMuted = false
    private(set) var progress: Int?
    private(set) var failed = false
    @ObservationIgnored private lazy var voice = ReplyVoice(folder)
    @ObservationIgnored private var preparation: Task<Void,Never>?
    @ObservationIgnored private var turn: Task<Void,Never>?
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var player: AVAudioPlayerNode?
    @ObservationIgnored private var lifecycle = VoiceRouteLifecycle()
    @ObservationIgnored private var routeObserver: NSObjectProtocol?
    @ObservationIgnored private var configObserver: NSObjectProtocol?
    @ObservationIgnored private var recovery: Task<Void,Never>?
    @ObservationIgnored private var playbackID = UUID()
    @ObservationIgnored private var unmute: (() -> Void)?
    @ObservationIgnored private var policy = ReplyPolicy()
    private static let format = AVAudioFormat(standardFormatWithSampleRate: ReplyVoice.sampleRate, channels: 1)!

    func setEnabled(_ on: Bool) {
        enabled = on
        UserDefaults.standard.set(on, forKey: Self.key)
        if !on {
            preparation?.cancel()
            preparation = nil
            progress = nil
            failed = false
            interrupt()
            finish()
        }
    }

    func prepare() {
        guard enabled, preparation == nil else { return }
        failed = false
        progress = 0
        preparation = Task { [self] in
            do {
                try await VoiceFiles.download(to: folder) { [weak self] value in
                    let percent = Int(value * 100)
                    Task { @MainActor in
                        guard let self, let old = self.progress else { return }
                        self.progress = max(old,percent)
                    }
                }
                try Task.checkCancellation()
                try await voice.load()
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
                preparation = nil
            }
            if !Task.isCancelled { progress = nil }
        }
    }

    func begin() {
        finish()
        guard enabled else { return }
        startSession()
    }

    private func startSession() {
        let session = lifecycle.start()
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in self?.routeChanged(session) }
        }
    }

    private func routeChanged(_ session: UUID) {
        guard lifecycle.accepts(session) else { return }
        if previewing { endPreview(); return }
        // Even if the engine survives, output may have moved to a loudspeaker.
        interrupt()
        recovery?.cancel()
        recovery = Task { [weak self] in
            do { try await Task.sleep(for:.milliseconds(250)) } catch { return }
            self?.startOutput(session)
        }
    }

    private func startOutput(_ session: UUID) {
        guard lifecycle.accepts(session), engine?.isRunning != true,
              (previewing || AVAudioSession.sharedInstance().category == .playAndRecord) else { return }
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        player = nil
        engine = nil
        let audio = AVAudioEngine(), node = AVAudioPlayerNode()
        audio.attach(node)
        do {
            try audio.connectNode(node, to: audio.mainMixerNode, format: Self.format)
            try audio.start()
        } catch { return }
        engine = audio
        player = node
        let identity = ObjectIdentifier(audio)
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: audio, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, let current = self.engine, ObjectIdentifier(current) == identity else { return }
                self.routeChanged(session)
            }
        }
    }

    private var suppressesMic: Bool {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        return outputs.isEmpty || !outputs.allSatisfy { [.headphones,.bluetoothHFP,.bluetoothLE].contains($0.portType) }
    }

    // Use the existing session so that controls, interruptions and duplex mic handling remain in sync.
    private static let cloudKey = "glide.voice.azure.enabled"
    private(set) var savedRegion = (try? VoiceKeychain.read())?.region
    private(set) var cloud = UserDefaults.standard.bool(forKey: cloudKey)

    private(set) var previewing = false
    private(set) var feedback: String?
    @ObservationIgnored private lazy var systemVoice = AVSpeechSynthesizer()
    @ObservationIgnored private var completion: VoiceCompletion?

    func chooseCloud(_ on: Bool) {
        endPreview()
        cloud = on && savedRegion != nil
        UserDefaults.standard.set(cloud, forKey: Self.cloudKey)
        if cloud { setEnabled(true) }
        feedback = nil
    }

    func deleteCloudKey() throws {
        try VoiceKeychain.remove()
        chooseCloud(false)
        savedRegion = nil
    }

    /// Validate once, then play exactly the audio returned by that request.
    func verifyAndPlay(_ account: AzureSpeech) async throws {
        endPreview()
        feedback = nil
        let samples = try await account.synthesize(MandarinText.sample)
        try Task.checkCancellation()
        try VoiceKeychain.save(account)
        savedRegion = account.region
        chooseCloud(true)
        preview(verified: samples)
    }

    func preview(verified: [Float]? = nil) {
        guard lifecycle.session == nil else { return }
        feedback = nil
        let audio = AVAudioSession.sharedInstance()
        do {
            try audio.setCategory(.playback, mode: .spokenAudio)
            try audio.setActive(true)
            previewing = true
            startSession()
            say(MandarinText.sample, verified: verified) { _ in }
        } catch {
            feedback = "无法启动试听，请检查音频输出。"
            try? audio.setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    func endPreview() {
        if previewing { finish() }
    }

    private func startPlaying(_ mute: @escaping @MainActor (Bool) -> Void) {
        if !previewing && suppressesMic {
            speakerMuted = true
            mute(true)
            unmute = { mute(false) }
        }
        playing = true
    }

    private func native(_ text: String, id: UUID, mute: @escaping @MainActor (Bool) -> Void) async throws {
        guard let voice = AVSpeechSynthesisVoice(language: "zh-CN") else {
            feedback = "请在 iPhone「设置 → 辅助功能 → 朗读内容」中下载普通话声音。"
            return
        }
        let phrase = AVSpeechUtterance(string:text)
        phrase.voice = voice
        phrase.rate = AVSpeechUtteranceDefaultSpeechRate
        let callback = VoiceCompletion { [weak self] in
            Task { @MainActor in
                try? await Task.sleep(for:.milliseconds(250))
                guard let self, self.playbackID == id else { return }
                self.completeTurn()
            }
        }
        completion = callback
        systemVoice.delegate = callback
        systemVoice.usesApplicationAudioSession = true
        startPlaying(mute)
        systemVoice.speak(phrase)
        try await Task.sleep(for:.seconds(18))
    }

    private func completeTurn() {
        if previewing { endPreview() } else { interrupt() }
    }

    func say(_ reply: String, verified: [Float]? = nil, mute: @escaping @MainActor (Bool) -> Void) {
        guard enabled || previewing, let session = lifecycle.session else { return }
        guard let text = policy.next(reply, now: ProcessInfo.processInfo.systemUptime) else { return }
        let languageHint = NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue
        let local = Locale.current.language.languageCode?.identifier ?? "zh"
        let chinese = MandarinText.useChinese(text, detected: languageHint, locale: local)
        let language = languageHint ?? "en"
        guard chinese || ReplyVoice.speaks(language) else { return }
        interrupt()
        feedback = nil
        let id = playbackID
        turn = Task {
            do {
                try await Task.sleep(for: .milliseconds(200))
                let samples: [Float]
                if chinese {
                    let line = MandarinText.spoken(text)
                    if cloud {
                        feedback = "正在连接晓晓…"
                        if let verified, previewing, text == MandarinText.sample {
                            samples = verified
                        } else {
                            guard let account = try VoiceKeychain.read() else { throw VoiceIssue.keychain }
                            samples = try await account.synthesize(line)
                        }
                        try Task.checkCancellation()
                        guard playbackID == id, lifecycle.accepts(session) else { return }
                        feedback = "晓晓 · 已通过 Azure 合成"
                    } else {
                        try await native(line, id: id, mute: mute)
                        if playbackID == id { completeTurn() }
                        return
                    }
                } else {
                    prepare()
                    await preparation?.value
                    try Task.checkCancellation()
                    guard !failed else { throw URLError(.cannotLoadFromNetwork) }
                    var out = try await voice.sound(for:text,language:language)
                    try Task.checkCancellation()
                    if !ReplyPolicy.fitsPlayback(seconds: Double(out.count) / ReplyVoice.sampleRate, suppressesMic: suppressesMic) {
                        out = try await voice.sound(for: ReplyPolicy.shortCue(language), language: language)
                    }
                    guard ReplyPolicy.fitsPlayback(seconds:Double(out.count)/ReplyVoice.sampleRate, suppressesMic:suppressesMic) else { return }
                    samples = out
                }
                try Task.checkCancellation()
                guard playbackID == id, lifecycle.accepts(session) else { return }
                startOutput(session)
                guard engine?.isRunning == true, let player, !samples.isEmpty,
                      let buffer = AVAudioPCMBuffer(pcmFormat:Self.format,frameCapacity:AVAudioFrameCount(samples.count)) else {
                    throw URLError(.cannotDecodeContentData)
                }
                buffer.frameLength = buffer.frameCapacity
                samples.withUnsafeBufferPointer {
                    buffer.floatChannelData![0].update(from:$0.baseAddress!,count:$0.count)
                }
                startPlaying(mute)
                schedule(buffer, on: player, id: id)
                try player.playAudio()
                try await Task.sleep(for:.seconds(Double(samples.count) / ReplyVoice.sampleRate + 1.5))
            } catch {
                if !Task.isCancelled && playbackID == id {
                    if let issue = error as? VoiceIssue { feedback = issue.hint }
                    else if cloud && chinese && feedback == "正在连接晓晓…" { feedback = VoiceIssue.network.hint }
                    else { feedback = "朗读中断，请检查音频输出。" }
                }
            }
            if !Task.isCancelled && playbackID == id { completeTurn() }
        }
    }

    private func schedule(_ buffer: AVAudioPCMBuffer, on player: AVAudioPlayerNode, id: UUID) {
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                try? await Task.sleep(for:.milliseconds(250))
                guard self?.playbackID == id else { return }
                self?.completeTurn()
            }
        }
    }

    func interrupt() {
        playbackID = UUID()
        turn?.cancel()
        turn = nil
        if completion != nil {
            systemVoice.delegate = nil
            systemVoice.stopSpeaking(at: .immediate)
            completion = nil
        }
        player?.stop()
        playing = false
        let restore = unmute
        unmute = nil
        speakerMuted = false
        restore?()
    }

    func finish() {
        lifecycle.end()
        recovery?.cancel()
        recovery = nil
        for observer in [routeObserver,configObserver].compactMap({ $0 }) {
            NotificationCenter.default.removeObserver(observer)
        }
        routeObserver = nil
        configObserver = nil
        unmute = nil // Capture is being torn down.
        interrupt()
        engine?.stop()
        player = nil
        engine = nil
        policy = ReplyPolicy()
        if previewing {
            previewing = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}

struct SpeakRepliesSwitch: View {
    let speech: SpokenReplies
    let audioReady: Bool
    let setEnabled: @MainActor @Sendable (Bool) -> Void
    var body: some View {
        VStack(spacing: 4) {
            let inputOnly = audioReady && AVAudioSession.sharedInstance().category == .record
            Toggle(isOn: Binding(get: { speech.enabled }, set: setEnabled)) {
                Label("朗读回复",systemImage:"speaker.wave.2")
            }.accessibilityIdentifier("speakReplies")
                .disabled(!speech.enabled && (!audioReady || inputOnly))
            if inputOnly {
                Text("当前麦克风通道不支持朗读。").font(.footnote)
            } else if let percent = speech.progress {
                Text("正在准备语音… \(percent)%").font(.footnote)
            } else if speech.failed {
                Button("重试下载语音") { speech.prepare() }
            }
            if let status = speech.feedback, speech.enabled {
                Text(status).font(.footnote).foregroundStyle(.secondary)
            }
        }.frame(maxWidth:340).padding(.bottom,16)
    }
}
