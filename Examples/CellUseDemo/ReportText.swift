// SkyPhone 中文版：本地化显示，不改变会话诊断文件的字段和值。
enum ReportText {
    static func label(_ value: String) -> String { labels[value] ?? value }
    private static let labels = [
        "sharingCancelled":"已取消共享","sharingStopped":"共享已停止","sharingBackgrounded":"切换到了后台",
        "sharingFirstFrameTimeout":"等待首帧超时","sharingPickerTimeout":"选择共享内容超时","sharingPanelTimeout":"共享面板未及时收起",
        "sharingUnavailable":"无法使用共享","sharingInterrupted":"共享中断","stopped":"手动停止","setupInterrupted":"设置中断",
        "connectionFailed":"连接失败","phoneDisconnected":"手机控制断开","channelClosed":"通道关闭","serviceEnded":"服务结束",
        "serviceError":"服务出错","confirmation":"需要确认","safetyBlocked":"已被安全检查拦截","hangup":"挂断",
        "invalidEvent":"无效事件","replyFailed":"回复失败","launch":"启动应用","shortcut":"快捷指令","home":"回到主屏幕",
        "move":"移动","click":"点击","drag":"拖动","hold":"长按","scroll":"滚动","hotkey":"组合键","press":"按键",
        "text":"文本","release":"松开","wait":"等待","sleep":"延时","inspect":"检查","confirm":"确认","feedback":"反馈",
        "unknown":"未知","accepted":"已接收","processed":"已处理","ended":"已结束","paused":"已暂停","oldView":"画面已过期",
        "frameTimeout":"等待画面超时","noVisibleChange":"无明显变化","screenChanged":"画面已变化","safetyCheck":"安全检查",
        "controlChanged":"控制状态已变化","unreadable":"无法读取","inputUnavailable":"输入不可用","invalidAction":"操作无效",
        "unsupported":"不支持","deliveryFailed":"操作未送达","contextChanged":"环境已变化","help":"协助","progress":"进度",
        "done":"完成","reply":"回复","cleared":"已清除","fineUp":"向上微调","fineDown":"向下微调","normalUp":"向上滚动",
        "normalDown":"向下滚动","largeUp":"大幅上滚","largeDown":"大幅下滚","horizontal":"横向滚动"
    ]
}
