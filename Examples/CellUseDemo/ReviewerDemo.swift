// SkyPhone 中文版：修改界面文字与本机提示。
import SwiftUI

struct ReviewerDemo: View {
    @Bindable var model: ProbeModel
    @Environment(\.dismiss) private var dismiss
    @State private var phoneSetup = false
    @State private var stopping = false

    var body: some View {
        NavigationStack {
            List {
                Section("练习会话") {
                    NavigationLink("试用语音指令示例") {
                        ReviewerPracticeSession()
                    }
                    Text("通过计算器示例了解如何聆听、执行和显示回复。演示使用样例数据。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("在此 iPhone 上检测") {
                    NavigationLink("测试麦克风") {
                        MicrophoneCheck()
                    }
                    NavigationLink("测试屏幕与触控") {
                        ReviewerPhoneCheck(model: model) {
                            phoneSetup = true
                        }
                    }
                    .accessibilityIdentifier("reviewer.phoneCheck")
                    Text("麦克风测试只在本机进行。屏幕与触控测试需要开启开发者模式的已配对 iPhone，只会点击本应用中的测试目标。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("完整会话") {
                    Text("在首页连接有 Skydive 权限的 ChatGPT 账号，测试实时语音、画面共享和跨应用控制。")
                }
            }
            .navigationTitle("演示模式")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成", action: close).disabled(stopping)
                }
            }
            .sheet(isPresented: $phoneSetup) {
                NavigationStack { PhoneSetup(model: model) }
            }
        }
        .interactiveDismissDisabled()
    }

    private func close() {
        guard !stopping else { return }
        stopping = true
        Task {
            if model.initialized || model.hasSession || model.localConnection.status == .connected {
                await model.stop()
                model.localConnection.disconnect()
            }
            dismiss()
        }
    }
}

private struct ReviewerPhoneCheck: View {
    @Bindable var model: ProbeModel
    let openSetup: () -> Void
    @State private var target = ProbeTargetControl()

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                #if targetEnvironment(simulator)
                ContentUnavailableView("需要 iPhone 真机", systemImage: "iphone",
                    description: Text("模拟器可以体验样例。配对、截屏和触控需要真机。"))
                #else
                if model.phoneReady {
                    Text(model.challenge)
                        .font(.system(size: 30, weight: .bold, design: .monospaced))
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                        .accessibilityLabel("屏幕验证标记：\(model.challenge)")
                    ProbeTargetButton(control: target, activated: model.selfTapPassed) {
                        model.testTargetActivated()
                    }.frame(height: 54)
                    Button("运行屏幕与触控测试") { model.runSelfTap(target: target) }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.testing)
                    Text("请保持此页可见，让应用自行点击目标。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Text(model.message).accessibilityIdentifier("reviewer.phoneResult")
                } else {
                    Text("按手机设置向导连接此 iPhone，再返回这里。")
                    Button("打开手机设置", action: openSetup).buttonStyle(.borderedProminent)
                }
                #endif
            }.padding(24).frame(maxWidth: .infinity)
        }
        .multilineTextAlignment(.center)
        .navigationTitle("屏幕与触控")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ReviewerPracticeSession: View {
    @State private var state = Phase.idle

    private enum Phase {
        case idle, listening, paused, reply, finished
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Label("模拟练习", systemImage: "play.rectangle")
                    .font(.headline).foregroundStyle(.secondary)
                switch state {
                case .idle:
                    Text("不登录、不共享屏幕或麦克风，练习使用会话控件。")
                    Button("开始练习") { state = .listening }.buttonStyle(.borderedProminent)
                case .listening:
                    Text("正在聆听").font(.title.bold())
                    Button("播放示例：在计算器中输入七") { state = .reply }
                        .buttonStyle(.borderedProminent)
                    Button("暂停练习") { state = .paused }
                case .paused:
                    Text("已暂停").font(.title.bold())
                    Button("继续练习") { state = .listening }.buttonStyle(.borderedProminent)
                case .reply:
                    Text("7").font(.system(size: 72, weight: .light, design: .monospaced))
                        .accessibilityLabel("计算器示例结果：七")
                    Text("示例回复：已在计算器中输入七。")
                    Button("再次体验") { state = .listening }
                case .finished:
                    Text("练习已结束").font(.title.bold())
                    Button("重新开始") { state = .idle }
                }
                if state == .listening || state == .paused || state == .reply {
                    Button("结束练习", role: .destructive) { state = .finished }
                }
            }.padding(24).frame(maxWidth: .infinity)
        }
        .multilineTextAlignment(.center)
        .navigationTitle("语音指令示例")
        .navigationBarTitleDisplayMode(.inline)
    }
}
