import Foundation
import ServiceManagement

/// 登录项注册（评审 B7）：优先 `SMAppService.mainApp`，失败或需审批时给出明确提示，
/// 并指引 `deploy/dev.pimac.core.plist` 的 launchd 兜底路径。
///
/// 设计约束：
/// - 本类型只做 ServiceManagement 调用与文案，不持有任何 SwiftUI 状态；界面状态落在
///   `AppModel.launchAtLogin*`，便于在没有 GUI 会话时单独验证状态映射。
/// - 任何失败都不吞：`register()` 抛错 → `.failed(reason:)`，需要用户批准 →
///   `.requiresApproval`；两种情况都会把兜底路径带进提示文案，禁止静默失败。
/// - `swift run PiMacApp` 产出的进程不是 .app bundle，`SMAppService.mainApp` 无法注册，
///   此时直接给出「先打包 .app」的提示，而不是让系统抛一个看不懂的错误。
struct LoginItemController {

    /// 登录项状态。`failed` 带原因字符串，界面必须原样展示。
    enum Status: Equatable {
        /// 未注册（用户没开过开机启动）
        case unregistered
        /// 已注册且已生效
        case enabled
        /// 系统已登记，但等待用户在「系统设置 > 通用 > 登录项」里批准
        case requiresApproval
        /// 注册失败（未打包、系统拒绝、签名不完整等）
        case failed(reason: String)
    }

    /// 仓库内的 launchd 兜底模板，路径与 `docs/REVIEW_FIXES.md` B7 一致。
    static let fallbackPlist = "deploy/dev.pimac.core.plist"

    /// launchd 兜底说明：给出可复制的命令，避免用户在提示里看到路径却不知道下一步做什么。
    static var fallbackHint: String {
        """
        兜底（launchd，常驻 picore 核心服务）：仓库内模板 \(fallbackPlist)，KeepAlive 使用 SuccessfulExit=false。
          sed -e "s#__REPO_ROOT__#$PWD#g" -e "s#__HOME__#$HOME#g" \(fallbackPlist) > ~/Library/LaunchAgents/dev.pimac.core.plist
          launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/dev.pimac.core.plist
        注意：该 plist 只常驻 Python 核心服务，不替代 macOS 应用的登录项；卸载用 launchctl bootout gui/$(id -u)/dev.pimac.core。
        """
    }

    /// 当前进程是否运行在 .app bundle 内。
    /// `swift run` / `swift build` 的裸可执行文件没有 bundle，SMAppService 无法登记。
    static var isBundled: Bool {
        Bundle.main.bundlePath.hasSuffix(".app") && Bundle.main.bundleIdentifier != nil
    }

    /// 读取系统当前状态（不改变任何设置）。
    func currentStatus() -> Status {
        guard Self.isBundled else { return Self.unbundledStatus }
        return Self.map(SMAppService.mainApp.status)
    }

    /// 注册 / 注销登录项。返回值即调用后的真实状态，调用方必须展示。
    func setEnabled(_ enabled: Bool) -> Status {
        guard Self.isBundled else { return Self.unbundledStatus }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            // 把系统错误原文带出去（例如「Operation not permitted」），不做美化。
            return .failed(reason: "\(error.localizedDescription)")
        }
        return Self.map(SMAppService.mainApp.status)
    }

    /// 打开「系统设置 > 通用 > 登录项」，供 needsApproval 场景让用户一键跳转批准。
    func openSystemSettingsLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }

    private static var unbundledStatus: Status {
        .failed(
            reason: "当前进程不是 .app bundle（由 swift run / swift build 直接启动），"
                + "SMAppService 无法注册登录项；请先执行 bash deploy/make_app_bundle.sh 打包后从 PiMac.app 启动。"
        )
    }

    private static func map(_ status: SMAppService.Status) -> Status {
        switch status {
        case .enabled:
            return .enabled
        case .notRegistered:
            return .unregistered
        case .requiresApproval:
            return .requiresApproval
        case .notFound:
            return .failed(
                reason: "系统尚未登记该 App 的登录项（SMAppService 返回 .notFound）。"
                    + "点击开关会重新尝试注册；若注册后仍是该状态，通常是 ad-hoc 签名或 bundle 标识不完整，"
                    + "可重新执行 bash deploy/make_app_bundle.sh 后再试。"
            )
        @unknown default:
            return .failed(reason: "SMAppService 返回了未知状态，无法判断登录项是否生效。")
        }
    }
}
