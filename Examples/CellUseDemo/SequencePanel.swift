// SkyPhone 中文版：修改界面文字与本机提示。
import SwiftUI
import UIKit

struct SequencePanel: View {
    let model: ProbeModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("两步结果：0 → 7 → 77").font(.headline)
            Text("序列：\(model.sequence.status)").font(.callout)
            if let reason = model.sequence.stopReason {
                Text("已停止：\(reason)").foregroundStyle(.orange)
            }
            Text("在固定位置点击两次，每次确认送达，两次之间更新画面。请自行核对数字，不使用文字识别或图像比对。").font(.caption)
            ForEach(model.sequence.actions, id: \.step) { action in
                HStack {
                    Image(systemName: action.commandAccepted ? "checkmark.circle.fill" : "circle")
                    Text("第 \(action.step) 次点击：\(action.commandAccepted ? "accepted" : action.commandAttempted ? "attempted" : "not attempted")")
                    if let seconds = action.commandBackgroundSeconds {
                        Text("\(seconds, specifier: "%.2f") 秒").monospacedDigit()
                    }
                }.font(.callout)
            }
            if let intermediate = model.sequenceIntermediate {
                Text("点击间隔截图，请核对数字 7").font(.subheadline.bold())
                Image(uiImage: UIImage(cgImage: intermediate.image))
                    .resizable().scaledToFit().frame(maxHeight: 240).privacySensitive()
            }
            if let result = model.sequenceResult {
                Text("第二次点击后，确认是否显示 77").font(.subheadline.bold())
                Image(uiImage: UIImage(cgImage: result.image))
                    .resizable().scaledToFit().frame(maxHeight: 300).privacySensitive()
                Button("我看到了 0、7、77 依次出现", action: model.confirmSequenceResult)
                    .buttonStyle(.borderedProminent)
                Text(model.sequence.userConfirmedZeroSevenSeventySeven
                     ? "已记录你的确认。请发送「查看报告」。"
                     : "只在确实出现该序列后确认。仅画面变化无法证明结果为 77。")
                    .font(.caption)
            }
        }
    }
}
