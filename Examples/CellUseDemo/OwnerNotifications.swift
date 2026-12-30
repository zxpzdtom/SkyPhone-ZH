// SkyPhone 中文版：修改界面文字与本机提示。
// Adapted from Mobile Dive 8fcd2f3 SessionNotices (Apache-2.0).
// Copyright 2026 PallavAg. Modified to require a matching SkyPhone request token.
import UserNotifications

@MainActor final class OwnerNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let shared = OwnerNotifications()
    static let prompt = "skyphone.owner.prompt"
    static let reply = "skyphone.owner.reply"
    weak var live: GlideLive?

    private override init() {
        super.init()
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let reply = UNTextInputNotificationAction(identifier:"reply", title:"回复", options:.authenticationRequired,
            textInputButtonTitle:"发送", textInputPlaceholder:"回复 SkyPhone")
        center.setNotificationCategories([
            UNNotificationCategory(identifier:Self.reply, actions:[reply], intentIdentifiers:[]),
            UNNotificationCategory(identifier:Self.prompt, actions:[
                UNNotificationAction(identifier:"deny", title:"不允许", options:.destructive),
                UNNotificationAction(identifier:"allow", title:"允许", options:.authenticationRequired)
            ], intentIdentifiers:[])
        ])
    }

    // Keep completion on the main queue, as required by this iOS delivery path.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler done: @escaping @Sendable () -> Void) {
        let action = response.actionIdentifier
        let token = (response.notification.request.content.userInfo["token"] as? String).flatMap(UUID.init)
        let text = (response as? UNTextInputNotificationResponse)?.userText
        DispatchQueue.main.async {
            defer { done() }
            guard let token, let live = self.live else { return }
            switch action {
            case "allow", "deny": live.answerOwnerPrompt(token, allow:action == "allow")
            case "reply": if let text { live.answerNotification(token, text:text) }
            default: break
            }
        }
    }
}
