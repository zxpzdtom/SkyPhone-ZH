// SkyPhone 中文版：修改界面文字与本机提示。
import SwiftUI

struct OwnerReview: View {
    let live: GlideLive
    let prompt: OwnerPrompt

    var body: some View {
        VStack(spacing:20) {
            Label("允许这一步操作？",systemImage:"hand.raised").font(.title2.bold())
            ScrollView {
                Text(verbatim:prompt.text).privacySensitive()
                    .frame(maxWidth:.infinity,alignment:.leading)
            }.frame(maxHeight:260)
            Text("手机控制正在等待确认，请在 90 秒内回应。")
                .font(.footnote).foregroundStyle(.secondary)
            HStack {
                Button("不允许",role:.cancel) { live.answerOwnerPrompt(prompt.id,allow:false) }
                    .buttonStyle(.bordered)
                Button("允许") { live.answerOwnerPrompt(prompt.id,allow:true) }
                    .buttonStyle(.borderedProminent)
            }.controlSize(.large)
            Button("结束会话",role:.destructive) { live.stop() }
        }
        .padding(24)
        .background(.regularMaterial,in:RoundedRectangle(cornerRadius:24))
        .padding()
        .frame(maxWidth:.infinity,maxHeight:.infinity)
        .background(Color.black.opacity(0.45).ignoresSafeArea())
        .accessibilityAddTraits(.isModal)
    }
}

struct OwnerComposer: View {
    let live: GlideLive
    @Binding var composing: Bool
    private enum Field { case compact, expanded }
    @FocusState private var focused: Field?
    @State private var draft = ""
    @State private var failed = false
    @ScaledMetric(relativeTo:.body) private var editorHeight: CGFloat = 105
    @State private var expanded = false

    private var valid: Bool { OwnerPrompt.words(draft) != nil }

    private func send() {
        guard composing, valid else { return }
        guard live.sendOwnerReply(draft) else { failed = true; return }
        draft = ""
        expanded = false
        composing = false
    }

    var body: some View {
        VStack(spacing:4) {
            if composing {
                if draft.trimmingCharacters(in:.whitespacesAndNewlines).utf8.count > 4000 {
                    Text("消息太长，请缩短后发送。").font(.footnote)
                } else if failed {
                    Text("消息未发送，请重试。").font(.footnote)
                }
                HStack(alignment:.bottom,spacing:4) {
                    Button {
                        expanded.toggle()
                        focused = expanded ? .expanded : .compact
                    } label: {
                        Image(systemName:expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                            .frame(width:44,height:44)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(expanded ? "收起消息" : "展开消息")
                    Group {
                        if expanded {
                            TextEditor(text:$draft)
                                .focused($focused, equals:.expanded)
                                .scrollContentBackground(.hidden)
                                .frame(height:min(editorHeight, 156))
                                .accessibilityLabel("给 SkyPhone 发消息")
                        } else {
                            TextField("给 SkyPhone 发消息…",text:$draft)
                                .focused($focused, equals:.compact)
                                .submitLabel(.send).onSubmit(send)
                        }
                    }
                    .padding(.vertical,expanded ? 4 : 11)
                    .privacySensitive()
                    .onChange(of:draft) { failed = false }
                    .onAppear { focused = expanded ? .expanded : .compact }
                    Button(action:send) {
                        Image(systemName:"arrow.up.circle.fill")
                            .font(.system(size:34)).frame(width:44,height:44)
                    }
                    .buttonStyle(.borderless).disabled(!valid)
                    .accessibilityLabel("发送消息")
                }
                .padding(.horizontal,4).padding(.vertical,3)
                .background(.white,in:RoundedRectangle(cornerRadius:25,style:.continuous))
                .overlay { RoundedRectangle(cornerRadius:25,style:.continuous).stroke(Color.accentColor.opacity(0.3)) }
                .padding(.horizontal,16).padding(.bottom,8)
            }
        }
    }
}
