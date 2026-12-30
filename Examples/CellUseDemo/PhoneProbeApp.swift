// SkyPhone 中文版：中文系统控件与日期格式。
import PhoneProbeCore
import SwiftUI
import UIKit

@main
struct PhoneProbeApp: App {
    init() {
        SessionActivity.clearPreviousSessions()
        ContinuedWork.shared.prepareConfiguration()
    }
    var body: some Scene {
        WindowGroup {
            Group {
                #if DEBUG && targetEnvironment(simulator)
                if ProcessInfo.processInfo.arguments.contains("-voice-preview") {
                    NavigationStack { VoiceSettings(speech: SpokenReplies()) }
                } else {
                    GlideHome()
                }
                #else
                GlideHome()
                #endif
            }.environment(\.locale, Locale(identifier: "zh-Hans-CN"))
        }
    }
}
