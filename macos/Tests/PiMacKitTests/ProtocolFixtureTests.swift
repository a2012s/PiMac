import XCTest
@testable import PiMacKit

/// 三端共用协议样例（`protocol/fixtures/messages.json`）在 Swift 侧的契约测试。
///
/// 目标：让 `protocol/bridge.schema.json` 的真源地位在 macOS 端被真实守住 ——
/// 样例由 `scripts/gen-protocol-fixtures.mjs` 从 schema 生成，与 picore / web
/// 读的是**同一份**文件；这里用现有 `JSONDecoder` 走真实的解码路径，验证：
/// 1. 每条样例都能按 `type` 分发到对应模型，关键字段非空；
/// 2. 字段名被改错时解码必须失败（不允许静默成功，否则三端会对残缺消息无感）。
///
/// 刻意不做 Swift 源码字段与 schema 的文本/AST 比对：模型允许缺省可选字段、
/// 也允许忽略未知字段，源码级比对必然误报。
final class ProtocolFixtureTests: XCTestCase {

    // MARK: - 样例加载

    private enum FixtureError: Error, CustomStringConvertible {
        case missing(URL)

        var description: String {
            switch self {
            case .missing(let url):
                return "无法读取协议样例：\(url.path)（请先运行 node scripts/gen-protocol-fixtures.mjs）"
            }
        }
    }

    /// `macos/Tests/PiMacKitTests/ProtocolFixtureTests.swift` → 仓库根目录。
    private static func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // PiMacKitTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // macos
            .deletingLastPathComponent()  // 仓库根
    }

    private func allFixtures() throws -> [String: [String: Any]] {
        let url = Self.repoRoot().appendingPathComponent("protocol/fixtures/messages.json")
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let fixtures = root["fixtures"] as? [String: [String: Any]],
              !fixtures.isEmpty
        else {
            throw FixtureError.missing(url)
        }
        return fixtures
    }

    private func fixture(_ name: String) throws -> [String: Any] {
        let fixtures = try allFixtures()
        guard let message = fixtures[name] else {
            throw FixtureError.missing(Self.repoRoot().appendingPathComponent("protocol/fixtures/messages.json#\(name)"))
        }
        return message
    }

    private func data(for message: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
    }

    private func decode<T: Decodable>(_ type: T.Type, _ message: [String: Any]) throws -> T {
        try JSONDecoder().decode(type, from: try data(for: message))
    }

    /// 按 `type` 走真实分发：有模型的协议族必须能被对应模型解码成功。
    ///
    /// 没有对应模型的消息（mac 端只发不收的 prompt / cfg.* / pair.* 等）只校验 envelope，
    /// 不在测试里假装有模型。
    private func assertDispatch(_ message: [String: Any], name: String) throws {
        let type = try XCTUnwrap(message["type"] as? String, "\(name): 缺少 type")
        switch type {
        case "hello.ack":
            _ = try decode(HelloAck.self, message)
        case "error":
            _ = try decode(ErrorMessage.self, message)
        case "stream.delta":
            _ = try decode(StreamDelta.self, message)
        case "stream.resend":
            _ = try decode(StreamResend.self, message)
        case "turn.started":
            _ = try decode(TurnStarted.self, message)
        case "turn.ended":
            _ = try decode(TurnEnded.self, message)
        case "ui.request":
            _ = try decode(UiRequest.self, message)
        case "ui.resolved":
            _ = try decode(UiResolved.self, message)
        case "event":
            _ = try decode(EventMessage.self, message)
        case "result":
            _ = try decode(ResultMessage.self, message)
        case "session.created", "session.switched":
            _ = try decode(SessionChangedMessage.self, message)
        case "messages.result":
            _ = try decode(MessagesResult.self, message)
        default:
            _ = try decode(Envelope.self, message)
        }
    }

    // MARK: - 正向：type 分发 + 关键字段非空

    func testEveryFixtureDispatchesToItsDeclaredType() throws {
        let fixtures = try allFixtures()
        XCTAssertGreaterThan(fixtures.count, 30, "样例数量异常，生成器可能漏了协议族")

        for name in fixtures.keys.sorted() {
            let message = try XCTUnwrap(fixtures[name])
            let envelope = try decode(Envelope.self, message)
            XCTAssertEqual(envelope.type, message["type"] as? String, "\(name): envelope.type 与样例 type 不一致")
            XCTAssertFalse(envelope.type.isEmpty, "\(name): type 为空")
            XCTAssertNotNil(envelope.id, "\(name): envelope.id 未被解析出来")
            try assertDispatch(message, name: name)
        }
    }

    func testHelloAckFixtureFields() throws {
        let ack = try decode(HelloAck.self, try fixture("hello.ack"))
        XCTAssertFalse(ack.protocolVersion.isEmpty, "protocolVersion 必须解析出来")
        XCTAssertTrue(ack.protocolVersion.contains("."), "协议版本应形如 1.0")
        XCTAssertFalse(ack.serverVersion.isEmpty)
        XCTAssertTrue(["full", "readonly"].contains(ack.mode), "mode 只能是 full / readonly，实际 \(ack.mode)")
        XCTAssertFalse(ack.capabilities.isEmpty, "capabilities 不应解析成空表")
    }

    func testStreamDeltaFixtureFields() throws {
        let delta = try decode(StreamDelta.self, try fixture("stream.delta"))
        XCTAssertFalse(delta.projectId.isEmpty)
        XCTAssertFalse(delta.turnId.isEmpty)
        XCTAssertFalse(delta.messageId.isEmpty)
        XCTAssertGreaterThanOrEqual(delta.seq, 1, "seq 自 1 起单调递增")
        XCTAssertFalse(delta.text.isEmpty)
        XCTAssertNotNil(StreamKind(rawValue: delta.kind), "kind 未命中 StreamKind：\(delta.kind)")
    }

    func testStreamResendFixtureFields() throws {
        let resend = try decode(StreamResend.self, try fixture("stream.resend"))
        XCTAssertFalse(resend.messageId.isEmpty)
        XCTAssertGreaterThanOrEqual(resend.fromSeq, 0)
        XCTAssertFalse(resend.deltas.isEmpty, "补发样例必须带至少一条片段")
        for chunk in resend.deltas {
            XCTAssertGreaterThanOrEqual(chunk.seq, 1)
            XCTAssertFalse(chunk.text.isEmpty)
            XCTAssertNotNil(StreamKind(rawValue: chunk.kind))
        }
    }

    func testUiRequestFixturesCoverFourPayloadKinds() throws {
        let fixtures = try allFixtures()
        let variants = fixtures.keys.filter { $0 == "ui.request" || $0.hasPrefix("ui.request/") }
        XCTAssertEqual(variants.count, 4, "ui.request 必须覆盖 select/confirm/input/editor 四种载荷")

        var kinds: Set<String> = []
        for name in variants.sorted() {
            let message = try XCTUnwrap(fixtures[name])
            let request = try decode(UiRequest.self, message)
            XCTAssertFalse(request.permissionId.isEmpty, "\(name): permissionId 必须解析出来")
            XCTAssertNotNil(request.createdAt, "\(name): createdAt 必须解析出来")
            XCTAssertNotNil(request.deadlineAt, "\(name): deadlineAt 必须解析出来")
            XCTAssertFalse(request.payload.title.isEmpty, "\(name): payload.title 必须解析出来")

            let expected = name == "ui.request" ? "select" : String(name.split(separator: "/").last ?? "")
            XCTAssertEqual(request.payload.kind, expected, "\(name): payload.kind 分发错误")
            kinds.insert(request.payload.kind)
        }
        XCTAssertEqual(kinds, ["select", "confirm", "input", "editor"])
    }

    func testSelectPayloadKeepsOptionsAndConfirmPayloadKeepsFlags() throws {
        let select = try decode(UiRequest.self, try fixture("ui.request"))
        guard case .select(let payload) = select.payload else {
            return XCTFail("ui.request 样例应分发到 select")
        }
        XCTAssertFalse(payload.options.isEmpty, "select 必须带至少一个选项")
        XCTAssertFalse(payload.options[0].value.isEmpty, "选项 value 不可为空")

        let confirm = try decode(UiRequest.self, try fixture("ui.request/confirm"))
        guard case .confirm(let confirmPayload) = confirm.payload else {
            return XCTFail("ui.request/confirm 样例应分发到 confirm")
        }
        XCTAssertFalse(confirmPayload.title.isEmpty)
    }

    func testTurnAndResolvedStatusEnums() throws {
        let ended = try decode(TurnEnded.self, try fixture("turn.ended"))
        XCTAssertTrue(["done", "aborted", "error"].contains(ended.status), "turn.ended.status 越界：\(ended.status)")

        let started = try decode(TurnStarted.self, try fixture("turn.started"))
        XCTAssertFalse(started.turnId.isEmpty)

        let resolved = try decode(UiResolved.self, try fixture("ui.resolved"))
        XCTAssertFalse(resolved.permissionId.isEmpty)
        XCTAssertTrue(["answered", "closed", "expired"].contains(resolved.status), "ui.resolved.status 越界：\(resolved.status)")
    }

    func testErrorEventAndSessionFixtures() throws {
        let errorMessage = try decode(ErrorMessage.self, try fixture("error"))
        XCTAssertFalse(errorMessage.error.code.isEmpty, "error.code 必须解析出来")
        XCTAssertFalse(errorMessage.error.message.isEmpty)

        let event = try decode(EventMessage.self, try fixture("event"))
        XCTAssertFalse(event.event.isEmpty)

        let created = try decode(SessionChangedMessage.self, try fixture("session.created"))
        XCTAssertFalse(created.sessionId?.isEmpty ?? true, "session.created.sessionId 必须解析出来")

        let switched = try decode(SessionChangedMessage.self, try fixture("session.switched"))
        XCTAssertFalse(switched.sessionId?.isEmpty ?? true, "session.switched.sessionId 必须解析出来")

        _ = try decode(ResultMessage.self, try fixture("result"))
        _ = try decode(MessagesResult.self, try fixture("messages.result"))
    }

    // MARK: - 反向：字段名被改错必须失败

    func testRenamedStreamDeltaFieldIsRejected() throws {
        var message = try fixture("stream.delta")
        message["txt"] = message.removeValue(forKey: "text")
        XCTAssertThrowsError(try decode(StreamDelta.self, message), "text 被改名为 txt 后仍解码成功：契约失守") { error in
            XCTAssertTrue(error is DecodingError, "应抛出 DecodingError，实际 \(error)")
        }
    }

    func testRenamedUiRequestFieldIsRejected() throws {
        var message = try fixture("ui.request/input")
        message["permId"] = message.removeValue(forKey: "permissionId")
        XCTAssertThrowsError(try decode(UiRequest.self, message), "permissionId 被改名为 permId 后仍解码成功：契约失守") { error in
            XCTAssertTrue(error is DecodingError, "应抛出 DecodingError，实际 \(error)")
        }
    }

    func testRenamedTurnEndedFieldIsRejected() throws {
        var message = try fixture("turn.ended")
        message["state"] = message.removeValue(forKey: "status")
        XCTAssertThrowsError(try decode(TurnEnded.self, message), "status 被改名为 state 后仍解码成功：契约失守") { error in
            XCTAssertTrue(error is DecodingError, "应抛出 DecodingError，实际 \(error)")
        }
    }

    // MARK: - 容忍策略：多一个未知字段不崩（与服务端向后扩展对齐）

    func testUnknownExtraFieldIsTolerated() throws {
        var message = try fixture("stream.delta")
        message["futureField"] = ["nested": true]
        let delta = try decode(StreamDelta.self, message)
        XCTAssertEqual(delta.seq >= 1, true)
        XCTAssertFalse(delta.text.isEmpty, "未知字段不应影响已知字段解析")
    }
}
