// SkyPhone 中文版：修改界面文字与本机提示。
import SwiftUI
import UIKit

struct AgentRunnerPanel: View {
    let run: OnDeviceAgentRun
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("测试任务：\(run.demo)").font(.headline)
            Text("状态：\(run.report.runner.status.rawValue)")
            Text("执行方式：\(run.report.executionMode)，\(run.report.minimumBackgroundSeconds, specifier: "%.0f") 秒后首次判断")
                .font(.caption)
            Text("提供画面 \(run.report.runner.observations.count) 次 · 接收操作 \(run.report.runner.acceptedInputCount) 次 · 等待 \(run.report.runner.waitCount) 次")
                .font(.caption)
            if let reason = run.report.runner.stopReason { Text("已停止：\(reason)").foregroundStyle(.orange) }
            Text("测试程序只检查运行流程，请自行核对画面中的结果。")
                .font(.caption)
            if run.demo == "calculator", let image = run.intermediateImage {
                Text("第一次点击后，确认是否显示 7")
                Image(uiImage: UIImage(cgImage: image.image))
                    .resizable().scaledToFit().frame(maxHeight: 240).privacySensitive()
            }
            if let image = run.finalImage {
                Text(run.demo == "calculator" ? "第二次点击后，确认是否显示 77" : "输入后请核对屏幕")
                Image(uiImage: UIImage(cgImage: image.image))
                    .resizable().scaledToFit().frame(maxHeight: 240).privacySensitive()
                if run.demo == "calculator" {
                    Button("我看到了 0、7、77 依次出现", action: run.confirmDemoResult)
                        .buttonStyle(.borderedProminent).disabled(run.report.runner.status != .completed)
                } else {
                    Button(run.demo == "swipe" ? "设置列表已滚动" : "草稿中的文字与测试内容完全一致", action: run.confirmControlResult)
                        .buttonStyle(.borderedProminent).disabled(run.report.runner.status != .completed)
                }
            }
            if run.report.userConfirmedZeroSevenSeventySeven || run.report.userConfirmedControlResult { Text("已记录你的确认。请发送「查看报告」。").font(.caption) }
        }
    }
}
