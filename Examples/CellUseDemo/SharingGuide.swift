// SkyPhone 中文版：修改界面文字与本机提示。
import SwiftUI

struct SharingGuide: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    step(1, "在 SkyPhone 中点 **开始共享**。")
                    step(2, "在 iPhone 的系统面板中点一次 **共享整个屏幕**。")
                    step(3, "等待倒数结束。若面板未收起，请立即点面板下方的空白处。")
                }
                .frame(maxWidth: 480, alignment: .leading)
                .padding(24)
            }
            .navigationTitle("如何共享屏幕")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func step(_ number: Int, _ instruction: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(number)").font(.headline).foregroundStyle(.blue)
            Text(instruction).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}
