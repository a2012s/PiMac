import Foundation
import PiMacKit

/// 无头冒烟：在终端里跑通「HTTP 登记项目 → WS hello → prompt → 流式文本 → 权限卡 → turn.ended」。
///
/// 用法：
///   PIMAC_PROJECT=/path/to/repo swift run PiMacSmoke "你好"
///   PIMAC_BASE_DIR=/tmp/pimac_smoke swift run PiMacSmoke "跑一轮"
@main
struct SmokeMain {
    static func main() async {
        let code = await Smoke().run()
        exit(code)
    }
}

struct Smoke {
    private let env = ProcessInfo.processInfo.environment

    func run() async -> Int32 {
        let projectPath = env["PIMAC_PROJECT"] ?? FileManager.default.currentDirectoryPath
        let promptText = CommandLine.arguments.dropFirst().joined(separator: " ").isEmpty
            ? "你好，请用一句话介绍你自己"
            : CommandLine.arguments.dropFirst().joined(separator: " ")

        log("冒烟开始 project=\(projectPath) prompt=\(promptText)")

        let configuration: BridgeConfiguration
        do {
            configuration = try BridgeConfiguration.load()
        } catch {
            log("配置加载失败：\(error.localizedDescription)")
            return 2
        }
        log("PiCore base=\(configuration.baseURL.absoluteString) ws=\(configuration.webSocketURL.absoluteString) token=\(configuration.maskedToken)")

        let http = PiCoreHTTPClient(bridge: configuration)
        var projectId: String?
        do {
            let health = try await http.health()
            log("health ok=\(health.ok ?? false) status=\(health.status ?? "-") mode=\(health.mode ?? "-") server=\(health.serverVersion ?? "-") pi=\(health.piVersion ?? "-")")
            let registered = try await http.openProject(path: projectPath)
            projectId = registered.projectId
            log("项目已登记 projectId=\(registered.projectId) name=\(registered.name)")
            if let sessions = try? await http.sessions() {
                log("会话数=\(sessions.items.count) root=\(sessions.root ?? "-")")
            }
        } catch {
            log("HTTP 阶段失败：\(describe(error))")
            return 3
        }

        guard let projectId else {
            log("未取得 projectId，终止")
            return 4
        }

        let client = BridgeClient(configuration: .init(bridge: configuration))
        await client.start()
        defer { Task { await client.stop(reason: "冒烟结束") } }

        guard await waitReady(client) else {
            log("握手失败：\(await client.currentState().label)")
            await client.stop(reason: "握手失败")
            return 5
        }
        if let ack = await client.helloAck() {
            log("hello.ack protocol=\(ack.protocolVersion) server=\(ack.serverVersion) mode=\(ack.mode) clientKind=\(ack.clientKind ?? "-")")
        }
        await client.setResumeProject(projectId)

        do {
            try await client.prompt(projectId: projectId, text: promptText)
            log("prompt 已发送")
        } catch {
            log("prompt 发送失败：\(describe(error))")
            await client.stop(reason: "发送失败")
            return 6
        }

        var streamed = ""
        var chunks = 0
        var permissions = 0
        var handledPermissions: Set<String> = []
        let deadline = Date().addingTimeInterval(60)

        eventLoop: for await event in client.events {
            switch event {
            case .streamDelta(let delta):
                if delta.kind == "text" {
                    streamed += delta.text
                    chunks += 1
                }
            case .permissionRequest(let request):
                // 服务端对同一 permissionId 会重复投递（on_open + deliver），验收脚本按 id 去重
                guard !handledPermissions.contains(request.permissionId) else { break }
                handledPermissions.insert(request.permissionId)
                permissions += 1
                log("权限卡 kind=\(request.payload.kind) permissionId=\(request.permissionId) title=\(request.payload.title)")
                if let payload = optionSummary(request.payload) {
                    log("  选项：\(payload)")
                }
                let decision = conservativeDecision(for: request)
                log("  作答：\(decision.auditLabel)")
                do {
                    try await client.respondPermission(permissionId: request.permissionId, projectId: projectId, decision: decision)
                } catch {
                    log("  回传失败：\(describe(error))")
                }
            case .turnEnded(let ended):
                log("turn.ended status=\(ended.status) turnId=\(ended.turnId)")
                break eventLoop
            case .serverError(let error):
                log("服务端错误 \(error.code)：\(error.message)")
                break eventLoop
            case .handshakeFailed(let failure):
                log("握手失败 \(failure.code)：\(failure.message)")
                break eventLoop
            default:
                break
            }
            if Date() > deadline {
                log("冒烟超时")
                break
            }
        }

        log("—— 结果 ——")
        log("delta 数=\(chunks) 权限卡=\(permissions) 文本长度=\(streamed.count) acceptedDelta=\(await client.deltaCount())")
        log("流式文本全文：\n\(streamed)")
        await client.stop(reason: "完成")

        let ok = chunks > 0 && permissions > 0 && !streamed.isEmpty
        log(ok ? "冒烟通过" : "冒烟未通过（缺少 delta 或权限卡）")
        return ok ? 0 : 7
    }

    private func waitReady(_ client: BridgeClient, timeout: TimeInterval = 15) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await client.currentState().isReady { return true }
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        return false
    }

    private func conservativeDecision(for request: UiRequest) -> PermissionDecision {
        switch request.payload {
        case .select(let payload):
            let index = payload.options.isEmpty ? 0 : min(max(payload.defaultIndex, 0), payload.options.count - 1)
            return .select(index: index)
        case .confirm(let payload):
            return .confirm(payload.default)
        case .input(let payload):
            return .input(payload.default ?? "smoke")
        case .editor(let payload):
            return .editor(payload.initialText)
        }
    }

    private func optionSummary(_ payload: PermissionPayload) -> String? {
        if case .select(let select) = payload {
            return select.options.map { $0.label }.joined(separator: " | ")
        }
        return nil
    }

    private func describe(_ error: Error) -> String {
        if let failure = error as? BridgeFailure {
            return "\(failure.code)：\(failure.message)"
        }
        return error.localizedDescription
    }

    private func log(_ message: String) {
        FileHandle.standardError.write(Data(("[smoke] " + message + "\n").utf8))
    }
}
