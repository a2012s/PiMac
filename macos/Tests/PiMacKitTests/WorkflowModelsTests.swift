import XCTest
@testable import PiMacKit

/// 三批工作流能力的模型解码测试：运行态快照、可选模型、检查点、收件箱。
///
/// 这些帧/响应都允许服务端缺省部分字段（老版本或某些项目没有 git），
/// 测试同时钉住「字段读对」与「缺字段不崩」两件事。
final class WorkflowModelsTests: XCTestCase {
    private let decoder = JSONDecoder()

    func testDecodeSessionStateWithPlanMode() throws {
        let json = """
        {"type":"session.state","projectId":"p1","sessionId":"s1","modelId":"claude-sonnet",
         "provider":"anthropic","modelName":"Sonnet","thinkingLevel":"high",
         "sessionName":"修 bug","isStreaming":false,"isCompacting":false,
         "messageCount":12,"planMode":true}
        """
        let state = try decoder.decode(SessionStateMessage.self, from: Data(json.utf8))
        XCTAssertEqual(state.projectId, "p1")
        XCTAssertEqual(state.sessionId, "s1")
        XCTAssertEqual(state.provider, "anthropic")
        XCTAssertEqual(state.modelId, "claude-sonnet")
        XCTAssertEqual(state.thinkingLevel, "high")
        XCTAssertEqual(state.messageCount, 12)
        XCTAssertEqual(state.planMode, true)
    }

    func testSessionStateToleratesMissingFields() throws {
        let json = """
        {"type":"session.state","sessionId":"s1"}
        """
        let state = try decoder.decode(SessionStateMessage.self, from: Data(json.utf8))
        XCTAssertEqual(state.sessionId, "s1")
        XCTAssertNil(state.planMode)
        XCTAssertNil(state.thinkingLevel)
        XCTAssertNil(state.modelId)
    }

    func testDecodeResultWithModelsPayload() throws {
        let json = """
        {"type":"result","id":"r1","action":"get_available_models",
         "result":{"models":[{"id":"claude-sonnet","provider":"anthropic","name":"Sonnet"},
                             {"id":"gpt-5","provider":"openai","name":""}]}}
        """
        let result = try decoder.decode(ResultMessage.self, from: Data(json.utf8))
        XCTAssertEqual(result.action, "get_available_models")
        let models = result.result?["models"]?.arrayValue ?? []
        XCTAssertEqual(models.count, 2)
        XCTAssertEqual(models[0]["id"]?.stringValue, "claude-sonnet")
        XCTAssertEqual(models[1]["provider"]?.stringValue, "openai")

        let option = ModelOption(id: "gpt-5", provider: "openai", name: "")
        XCTAssertEqual(option.key, "openai/gpt-5")
        XCTAssertEqual(option.displayName, "gpt-5")
        XCTAssertEqual(option.providerLabel, "openai")
    }

    func testThinkingLevelCasesAndLabels() {
        XCTAssertEqual(ThinkingLevel.allCases.map(\.rawValue), ["off", "minimal", "low", "medium", "high", "xhigh"])
        XCTAssertEqual(ThinkingLevel.off.label, "关闭")
        XCTAssertEqual(ThinkingLevel.high.label, "高")
    }

    func testDecodeCheckpointsPayload() throws {
        let json = """
        {"projectId":"p1","checkpoints":[
          {"checkpointId":"turn-1","commit":"0123456789abcdef","createdAt":1766200000.5,"label":"修登录"},
          {"checkpointId":"turn-2","commit":"abcdef0123456789","createdAt":1766200100,"label":null}
        ]}
        """
        let payload = try decoder.decode(CheckpointsPayload.self, from: Data(json.utf8))
        let checkpoints = payload.checkpoints ?? []
        XCTAssertEqual(checkpoints.count, 2)
        XCTAssertEqual(checkpoints[0].checkpointId, "turn-1")
        XCTAssertEqual(checkpoints[0].shortCommit, "0123456")
        XCTAssertEqual(checkpoints[0].label, "修登录")
        XCTAssertNil(checkpoints[1].label)
    }

    func testDecodeInboxPayload() throws {
        let json = """
        {"count":2,
         "permissions":[{"type":"ui.request","permissionId":"perm-1","projectId":"p1",
                         "createdAt":1,"deadlineAt":2,"payload":{"kind":"confirm","title":"继续？"}}],
         "crashed":[{"projectId":"p1","name":"demo","state":"crashed","pid":123,
                     "sessionId":"s1","turnId":"t1","lastError":"boom"}],
         "busy":[{"projectId":"p2","name":"other","state":"busy"}]}
        """
        let payload = try decoder.decode(InboxPayload.self, from: Data(json.utf8))
        XCTAssertEqual(payload.count, 2)
        XCTAssertEqual(payload.permissions?.count, 1)
        XCTAssertEqual(payload.permissions?.first?.permissionId, "perm-1")
        XCTAssertEqual(payload.crashed?.first?.lastError, "boom")
        XCTAssertEqual(payload.crashed?.first?.pid, 123)
        XCTAssertEqual(payload.busy?.first?.projectId, "p2")
    }
}
