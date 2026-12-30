// SkyPhone 中文版：修改界面文字与本机提示。
import SwiftUI
import CellUse

struct GlidePanel: View {
    let model: ProbeModel
    @State private var vision = false
    @State private var command = "Scroll down"
    @State private var key = ""
    @State private var confirm = false
    @FocusState private var editing: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("控制模式", selection: $vision) {
                Text("本机").tag(false)
                Text("OpenAI 视觉").tag(true)
            }.pickerStyle(.segmented)
            Text("需要我做什么？").font(.title2.bold())
            TextField("输入或口述指令", text: $command, axis: .vertical)
                .lineLimit(1...4).focused($editing).textFieldStyle(.roundedBorder)
            if vision {
                SecureField("OpenAI API 密钥", text: $key)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                    .textFieldStyle(.roundedBorder).privacySensitive().focused($editing)
                Text("最多执行三次操作。每一步都会将指令和整张截图发送给 OpenAI，并产生 API 费用。请勿在敏感页面测试，点击位置可能有误。")
            } else {
                HStack {
                    ForEach(["Scroll down", "Tap General", "Type Hello"], id: \.self) { sample in
                        Button(sample) { command = sample }.buttonStyle(.bordered).controlSize(.small)
                    }
                }
                Text("支持英文指令 Scroll up、Scroll down、Tap 后接唯一可见标签，或 Type 后接不超过 32 个可打印的 ASCII 字符。本机模式下，画面只留在手机上。")
            }
            Text("先准备目标应用。启动后在 4 秒内切换过去，返回这里即可停止。")
                .font(.callout.bold())
            if let run = model.agentRun {
                Text("\(run.report.runner.status.rawValue.capitalized) · 已接受 \(run.report.runner.acceptedInputCount) 次输入").bold()
                if let reason = run.report.runner.stopReason { Text(reason) }
                Text(model.glideStatus)
                Text("关闭此页并重新连接，即可执行其他任务。")
            } else {
                Button {
                    editing = false
                    confirm = true
                } label: {
                    Label("开始任务", systemImage: "play.fill").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(!model.canArmControlDemo || (vision ? key.isEmpty || command.isEmpty : GlideCommand.local(command) == nil && LabelAgent.label(command) == nil))
                if !model.canArmControlDemo { Text("返回手机设置进行连接。").foregroundStyle(.secondary) }
            }
        }
        .font(.subheadline)
        .padding().background(.indigo.opacity(0.07), in: RoundedRectangle(cornerRadius: 22))
        .confirmationDialog(vision ? "向 OpenAI 发送截图，并允许最多三次操作？" : "允许在下一个应用中操作一次？", isPresented: $confirm, titleVisibility: .visible) {
            Button("开始并切换应用") {
                model.armGlide(goal: command, key: vision ? key.trimmingCharacters(in: .whitespacesAndNewlines) : nil)
                key = ""
            }
        }
    }
}
