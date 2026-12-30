// SkyPhone 中文版：修改界面文字与本机提示。
import SwiftUI

struct TrojanSettings: View {
    let saved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var profile = TrojanProfile()
    @State private var port = "443"
    @State private var hasSavedNode = false
    @State private var loadFailed = false
    @State private var didLoad = false
    @State private var confirmingRemoval = false
    @State private var testing: Task<Void, Never>?
    @State private var feedback = ""

    private func draft() throws -> TrojanProfile {
        var node = profile
        node.host = node.host.trimmingCharacters(in: .whitespacesAndNewlines)
        node.sni = node.sni.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let number = UInt16(port) else { throw TrojanFailure.invalid }
        node.port = number
        try node.validate()
        return node
    }

    private func load() {
        do {
            let stored = try TrojanVault.read()
            profile = stored ?? TrojanProfile()
            profile.enabled = UserDefaults.standard.bool(forKey: TrojanVault.enabledKey)
            if profile.enabled && stored?.enabled != true { throw TrojanFailure.vault }
            port = String(profile.port)
            hasSavedNode = stored != nil
            loadFailed = false
            feedback = ""
        } catch {
            loadFailed = true
            feedback = TrojanFailure.vault.localizedDescription
        }
    }

    private func save() {
        do {
            if profile.enabled {
                try TrojanVault.save(draft())
            }
            UserDefaults.standard.set(profile.enabled, forKey: TrojanVault.enabledKey)
            saved()
            dismiss()
        } catch { feedback = error.localizedDescription }
    }

    private func test() {
        testing = Task { @MainActor in
            defer { testing = nil }
            do {
                let node = try draft()
                var results: [String] = []
                for host in ["chatgpt.com", "auth.openai.com"] {
                    try Task.checkCancellation()
                    feedback = (results + ["正在测试 " + host + "…"]).joined(separator: "\n")
                    do {
                        let status = try await TrojanRoute.test(node, host: host)
                        results.append("\(host) · HTTP \(status)")
                    } catch {
                        try Task.checkCancellation()
                        results.append(host + " · " + error.localizedDescription)
                    }
                }
                feedback = results.joined(separator: "\n")
            } catch is CancellationError {
                feedback = ""
            } catch { feedback = error.localizedDescription }
        }
    }

    var body: some View {
        Form {
            if loadFailed {
                if UserDefaults.standard.bool(forKey: TrojanVault.enabledKey) {
                    Button("关闭自动代理") {
                        UserDefaults.standard.set(false, forKey: TrojanVault.enabledKey)
                        saved()
                        dismiss()
                    }
                }
                Button("重新加载设置") { load() }
            } else {
                Section {
                    Toggle("自动代理", isOn: $profile.enabled)
                } footer: {
                    Text("开启后，SkyPhone 在请求 ChatGPT 账号信息和建立会话时按需连接。手机控制仍在本机完成，WebRTC 音视频和浏览器登录使用各自的网络连接。")
                }
                .disabled(testing != nil)

                if profile.enabled {
                    Section {
                        TextField("服务器域名或 IP", text: $profile.host)
                            .keyboardType(.URL)
                        TextField("端口", text: $port).keyboardType(.numberPad)
                        SecureField("Trojan 密码", text: $profile.password)
                            .textContentType(nil)
                        TextField("TLS 服务器名称（可选）", text: $profile.sni)
                            .keyboardType(.URL)
                    } header: {
                        Text("Trojan · 基于 TLS 的 TCP")
                    } footer: {
                        Text("请填写单个节点，不要填写订阅地址。若证书名与服务器不同，请用证书名作为 SNI。设置保存在本机钥匙串中，关闭代理会保留已保存的节点。")
                    }
                    .privacySensitive()
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .disabled(testing != nil)
                    Section {
                        if let testing {
                            HStack {
                                ProgressView()
                                Button("取消测试") { testing.cancel() }
                            }
                        } else {
                            Button("测试连接") { test() }
                        }
                    } footer: {
                        Text("使用所填设置测试，不会保存或发送账号凭据。收到 HTTP 状态码只代表 HTTPS 有响应，无法证明账号权限或语音会话可用。")
                    }
                }
            }
            if !feedback.isEmpty { Section { Text(feedback).font(.footnote) } }
            if hasSavedNode || loadFailed {
                Button("移除已保存的节点", role: .destructive) { confirmingRemoval = true }
                    .disabled(testing != nil)
            }
        }
        .navigationTitle("自动代理")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") { save() }
                    .disabled(!didLoad || loadFailed || testing != nil)
            }
        }
        .confirmationDialog("移除已保存的 Trojan 节点并恢复系统网络？",
                            isPresented: $confirmingRemoval, titleVisibility: .visible) {
            Button("移除节点", role: .destructive) {
                do {
                    try TrojanVault.clear()
                    UserDefaults.standard.set(false, forKey: TrojanVault.enabledKey)
                    saved()
                    dismiss()
                } catch { feedback = error.localizedDescription }
            }
        }
        .onAppear {
            if !didLoad { didLoad = true; load() }
        }
        .onDisappear { testing?.cancel() }
        .onChange(of: profile.host) { feedback = "" }
        .onChange(of: profile.password) { feedback = "" }
        .onChange(of: port) { feedback = "" }
        .onChange(of: profile.sni) { feedback = "" }
    }
}
