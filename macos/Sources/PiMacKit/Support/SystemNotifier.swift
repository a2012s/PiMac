import Foundation

/// 系统通知：走 `osascript display notification`，不依赖 App Bundle 标识符。
///
/// 为什么不用 `UserNotifications`：`swift run PiMacApp` 直接跑裸可执行文件时没有
/// bundleProxy，`UNUserNotificationCenter.current()` 会直接崩溃。osascript 在
/// 裸进程与打包后的 .app 里都能工作，且不需要额外权限申请。
public struct SystemNotifier: Sendable {
    public init() {}

    /// 发一条通知。`body` 过长时截断，避免通知中心溢出。
    public func notify(title: String, body: String, subtitle: String? = nil) {
        let safeBody = Self.escape(String(body.prefix(200)))
        var script = "display notification \"\(safeBody)\" with title \"\(Self.escape(title))\""
        if let subtitle, !subtitle.isEmpty {
            script += " subtitle \"\(Self.escape(subtitle))\""
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            PiLog.warn("系统通知发送失败：\(error.localizedDescription)", "notify")
        }
    }

    /// AppleScript 字符串字面量转义：反斜杠、双引号，换行压成空格。
    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }
}
