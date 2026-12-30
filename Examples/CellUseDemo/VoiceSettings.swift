// SkyPhone 中文版：使用本机语音或用户本人的 Azure Speech 资源。
import AVFoundation
import SwiftUI

struct VoiceSettings: View {
    let speech: SpokenReplies
    @State private var input = ""
    @State private var region = AzureSpeech.defaultRegion
    @State private var message: String?
    @State private var replacing = false
    @State private var advanced = false
    @State private var deleting = false
    @State private var check: Task<Void,Never>?
    @FocusState private var editingKey: Bool
    @Environment(\.scenePhase) private var phase

    private var needsKey: Bool { speech.savedRegion == nil || replacing }
    private var checking: Bool { check != nil }

    var body: some View {
        Form {
            Section {
                Toggle("朗读回复", isOn: Binding(get: { speech.enabled }, set: speech.setEnabled))
                    .accessibilityIdentifier("voice.enabled")
            } footer: {
                Text("朗读提问的答案和需要你确认的提示。打开应用等操作通常保持安静。")
            }
            Section("中文声音") {
                option("晓晓", "高清普通话女声 · 1.05 倍速", "waveform", true)
                option("iPhone 中文语音", "在本机合成，无需 Key", "iphone", false)
            }
            azureSection
            Section {
                Button {
                    message = nil
                    editingKey = false
                    if speech.previewing { speech.endPreview() } else { speech.preview() }
                } label: {
                    Label(speech.previewing ? "停止试听" : (speech.cloud ? "试听晓晓" : "试听 iPhone 语音"),
                          systemImage: speech.previewing ? "stop.fill" : "play.fill")
                }.accessibilityIdentifier("voice.preview")
                if let info = speech.feedback, message == nil {
                    Text(info).font(.footnote).foregroundStyle(.secondary)
                }
            } footer: {
                Text("试听只朗读固定示例，无需登录或共享屏幕。长回复可在「回复记录」中查看全文。")
            }
        }
        .disabled(checking)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("语音回复")
        .navigationBarTitleDisplayMode(.inline)
        .alert("删除晓晓的 Key？", isPresented: $deleting) {
            Button("删除", role: .destructive) {
                do {
                    try speech.deleteCloudKey()
                    input = ""
                    message = nil
                    region = AzureSpeech.defaultRegion
                    replacing = false
                } catch { message = VoiceIssue.keychain.hint }
            }
            Button("取消", role: .cancel) {}
        } message: { Text("只删除这台 iPhone 保存的 Key，并切回本机语音。") }
        .onAppear { region = speech.savedRegion ?? AzureSpeech.defaultRegion }
        .onDisappear { cancel() }
        .onChange(of: phase) { _, next in if next == .background { cancel() } }
    }

    private var azureSection: some View {
        Section {
            if needsKey {
                SecureField("粘贴 Azure Speech Key", text: $input)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                    .focused($editingKey)
                    .privacySensitive()
                    .accessibilityIdentifier("voice.key")
                    .submitLabel(.done)
                    .onSubmit { editingKey = false }
                    .onChange(of: input) { _, _ in message = nil }
                DisclosureGroup("高级设置", isExpanded: $advanced) {
                    Picker("资源区域", selection: $region) {
                        Text("美国东部").tag("eastus")
                        Text("欧洲西部").tag("westeurope")
                        Text("东南亚").tag("southeastasia")
                        Text("中国北部 3").tag("chinanorth3")
                    }.accessibilityIdentifier("voice.region")
                    Text("当前区域为 \(region)，需与 Azure 语音资源一致。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Button(action: verify) {
                    HStack(spacing: 8) {
                        if checking { ProgressView() }
                        else { Image(systemName: "play.fill") }
                        Text(checking ? "正在验证并合成…" : "保存并试听晓晓").fontWeight(.semibold)
                    }.frame(maxWidth: .infinity, minHeight: 30)
                }
                .buttonStyle(.borderedProminent)
                .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("voice.save")
                if replacing {
                    Button("取消更换") {
                        input = ""
                        replacing = false
                        message = nil
                        region = speech.savedRegion ?? AzureSpeech.defaultRegion
                    }
                }
            } else {
                LabeledContent("Key 已保存", value: speech.savedRegion ?? "")
                Button("更换 Key") { message = nil; replacing = true; editingKey = true }
                Button("删除 Key", role: .destructive) { deleting = true }
            }
            if let message {
                Text(message).font(.footnote).foregroundStyle(.red)
                    .accessibilityIdentifier("voice.error")
            }
        } header: { Text("晓晓") } footer: {
            Text(needsKey
                ? "使用 Azure 语音资源的 Key。验证成功后自动开启朗读。Key 仅保存在此 iPhone 的钥匙串中。试听和朗读会将文字直接发给微软 Azure，可能计费。"
                : "晓晓将待朗读的文字直接发给微软 Azure，可能计费。请勿用于朗读敏感信息。")
        }
    }

    private func verify() {
        guard check == nil else { return }
        editingKey = false
        message = nil
        check = Task { @MainActor in
            defer { if !Task.isCancelled { check = nil } }
            do {
                try Task.checkCancellation()
                let resource = try AzureSpeech(key: input, region: region)
                try await speech.verifyAndPlay(resource)
                input = ""
                replacing = false
                advanced = false
            } catch {
                if !Task.isCancelled { message = (error as? VoiceIssue ?? .network).hint }
            }
        }
    }

    private func cancel() {
        check?.cancel()
        check = nil
        input = ""
        speech.endPreview()
    }

    private func option(_ title: String, _ subtitle: String, _ icon: String, _ cloud: Bool) -> some View {
        Button {
            message = nil
            if cloud && speech.savedRegion == nil {
                editingKey = true
            } else {
                editingKey = false
                speech.chooseCloud(cloud)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon).frame(width: 24)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).foregroundStyle(.primary)
                    Text(subtitle).foregroundStyle(.secondary).font(.footnote)
                }.foregroundStyle(Color.primary)
                Spacer()
                if cloud == speech.cloud { Image(systemName: "checkmark").bold() }
                else if cloud && speech.savedRegion == nil {
                    Text("填写 Key").font(.footnote)
                }
            }.contentShape(Rectangle())
        }.accessibilityAddTraits(cloud == speech.cloud ? .isSelected : [])
    }
}

// Each utterance has its own delegate. Delayed completions cannot unmute a newer reply.
final class VoiceCompletion: NSObject, AVSpeechSynthesizerDelegate, Sendable {
    let finish: @Sendable () -> Void
    init(_ finish: @escaping @Sendable () -> Void) { self.finish = finish }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { finish() }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) { finish() }
}
