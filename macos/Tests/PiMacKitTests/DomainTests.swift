import XCTest
@testable import PiMacKit

@MainActor
final class SessionStoreTests: XCTestCase {
    private func delta(_ seq: Int, _ text: String, kind: String = "text", messageId: String = "m1") -> StreamDelta {
        StreamDelta(projectId: "p1", turnId: "t1", messageId: messageId, seq: seq, text: text, kind: kind)
    }

    func testAcceptAppendsTextAndCountsSeq() {
        let store = SessionStore()
        store.startTurn(TurnStarted(projectId: "p1", turnId: "t1", sessionId: "s1", messageId: nil, startedAt: nil))

        XCTAssertTrue(store.accept(delta(1, "你")))
        XCTAssertTrue(store.accept(delta(2, "好")))
        XCTAssertEqual(store.acceptedDeltaCount, 2)
        XCTAssertEqual(store.droppedDeltaCount, 0)

        let message = try! XCTUnwrap(store.messages.last)
        XCTAssertEqual(message.text, "你好")
        XCTAssertEqual(message.status, .streaming)
        XCTAssertTrue(store.isStreaming)
    }

    func testAcceptDropsDuplicateAndOutOfOrderSeq() {
        let store = SessionStore()
        store.startTurn(TurnStarted(projectId: "p1", turnId: "t1", sessionId: nil, messageId: nil, startedAt: nil))

        XCTAssertTrue(store.accept(delta(1, "A")))
        XCTAssertTrue(store.accept(delta(2, "B")))
        XCTAssertFalse(store.accept(delta(2, "B")), "重复 seq 必须被丢弃")
        XCTAssertFalse(store.accept(delta(1, "A")), "乱序旧包必须被丢弃")

        XCTAssertEqual(store.acceptedDeltaCount, 2)
        XCTAssertEqual(store.droppedDeltaCount, 2)
        XCTAssertEqual(store.messages.last?.text, "AB")
    }

    func testThinkingKindGoesToSeparateBuffer() {
        let store = SessionStore()
        store.startTurn(TurnStarted(projectId: "p1", turnId: "t1", sessionId: nil, messageId: nil, startedAt: nil))

        store.accept(delta(1, "思考中", kind: "thinking"))
        store.accept(delta(2, "正文", kind: "text"))

        let message = try! XCTUnwrap(store.messages.last)
        XCTAssertEqual(message.thinking, "思考中")
        XCTAssertEqual(message.text, "正文")
    }

    func testResendOverlapReplacesInsteadOfDuplicating() {
        let store = SessionStore()
        store.startTurn(TurnStarted(projectId: "p1", turnId: "t1", sessionId: nil, messageId: nil, startedAt: nil))
        store.accept(delta(1, "AB"))

        // 服务端从 seq=1 重发，含已渲染的 AB 与新的 C
        store.apply(
            StreamResend(
                projectId: "p1",
                turnId: "t1",
                messageId: "m1",
                fromSeq: 1,
                deltas: [
                    StreamChunk(seq: 1, text: "A", kind: "text"),
                    StreamChunk(seq: 2, text: "B", kind: "text"),
                    StreamChunk(seq: 3, text: "C", kind: "text"),
                ]
            )
        )

        XCTAssertEqual(store.messages.last?.text, "ABC")
        XCTAssertEqual(store.resendCount, 1)
    }

    func testFinishMarksStreamingMessagesTerminal() {
        let store = SessionStore()
        store.startTurn(TurnStarted(projectId: "p1", turnId: "t1", sessionId: nil, messageId: nil, startedAt: nil))
        store.accept(delta(1, "ok"))
        store.finish(TurnEnded(projectId: "p1", turnId: "t1", status: "done", reason: "settled", endedAt: nil, error: nil))

        XCTAssertFalse(store.isStreaming)
        XCTAssertEqual(store.turnStatus, .done)
        XCTAssertEqual(store.messages.last?.status, .done)
        XCTAssertNil(store.activeTurnId)
    }

    /// 回归：turn.ended 之后迟到的 stream.delta 不得把 isStreaming 重新置真。
    /// 服务端广播队列与 tick 线程的调度曾让本轮尾巴 delta 落到 turn.ended 之后，
    /// 界面会永久停在「正在处理」，但服务端状态其实已经 ready。
    func testLateDeltaAfterTurnEndedIsDropped() {
        let store = SessionStore()
        store.startTurn(TurnStarted(projectId: "p1", turnId: "t1", sessionId: nil, messageId: nil, startedAt: nil))
        XCTAssertTrue(store.accept(delta(1, "正文")))
        store.finish(TurnEnded(projectId: "p1", turnId: "t1", status: "done", reason: "settled", endedAt: nil, error: nil))
        XCTAssertFalse(store.isStreaming)

        XCTAssertFalse(store.accept(delta(2, "迟到的尾巴")), "turn.ended 之后的增量必须被丢弃")
        XCTAssertFalse(store.isStreaming, "迟到增量不得复活流式状态")
        XCTAssertEqual(store.turnStatus, .done)
        XCTAssertEqual(store.messages.last?.status, .done)
        XCTAssertEqual(store.messages.last?.text, "正文")
        XCTAssertEqual(store.droppedDeltaCount, 1)
    }

    func testLocalUserPromptEcho() {
        let store = SessionStore()
        let id = store.appendUserPrompt("你好")
        XCTAssertEqual(store.messages.last?.messageId, id)
        XCTAssertEqual(store.messages.last?.role, .user)
    }

    // MARK: - message.user（手机端来源）

    private func userMessage(
        _ text: String,
        messageId: String = "m-phone",
        origin: String = "pwa",
        originLabel: String? = "iPhone"
    ) -> MessageUser {
        MessageUser(
            projectId: "p1",
            turnId: "t1",
            messageId: messageId,
            text: text,
            imageCount: nil,
            origin: origin,
            originLabel: originLabel,
            at: nil,
            steer: nil
        )
    }

    func testAdoptExternalUserMessageFromPhone() {
        let store = SessionStore()
        store.adoptExternalUserMessage(userMessage("手机上说的一句"))

        XCTAssertEqual(store.messages.count, 1)
        XCTAssertEqual(store.messages.last?.role, .user)
        XCTAssertEqual(store.messages.last?.text, "手机上说的一句")
        XCTAssertEqual(store.messages.last?.messageId, "m-phone")
        XCTAssertEqual(store.messages.last?.origin, "pwa")
        XCTAssertEqual(store.messages.last?.originLabel, "iPhone")
    }

    /// 本机自己发的 prompt：服务端会同一句话再广播一次，界面不能出现两条。
    func testLocalEchoIsReplacedByServerMessage() {
        let store = SessionStore()
        store.appendUserPrompt("本机说的话")
        XCTAssertEqual(store.messages.count, 1)

        store.adoptExternalUserMessage(
            userMessage("本机说的话", messageId: "m-local", origin: "mac", originLabel: "本机")
        )

        XCTAssertEqual(store.messages.count, 1, "本机回显必须被服务端帧接管，不能重复")
        XCTAssertEqual(store.messages.last?.messageId, "m-local")
        XCTAssertEqual(store.messages.last?.origin, "mac")
    }

    /// 断线重放同一条 messageId：只刷新内容，不追加。
    func testAdoptExternalUserMessageIsIdempotent() {
        let store = SessionStore()
        store.adoptExternalUserMessage(userMessage("第一版", messageId: "m-1"))
        store.adoptExternalUserMessage(userMessage("第二版", messageId: "m-1"))

        XCTAssertEqual(store.messages.count, 1)
        XCTAssertEqual(store.messages.last?.text, "第二版")
    }

    /// 回归：补发只覆盖重叠 seq，不能把 fromSeq 之前已渲染的前缀清掉。
    func testResendKeepsLocalPrefixBeforeFromSeq() {
        let store = SessionStore()
        store.startTurn(TurnStarted(projectId: "p1", turnId: "t1", sessionId: nil, messageId: nil, startedAt: nil))
        store.accept(delta(1, "A"))
        store.accept(delta(2, "B"))
        store.accept(delta(3, "C"))

        // 服务端只补发 seq 2..4（fromSeq=2），seq 1 的 "A" 必须保留
        store.apply(
            StreamResend(
                projectId: "p1",
                turnId: "t1",
                messageId: "m1",
                fromSeq: 2,
                deltas: [
                    StreamChunk(seq: 2, text: "B", kind: "text"),
                    StreamChunk(seq: 3, text: "C", kind: "text"),
                    StreamChunk(seq: 4, text: "D", kind: "text"),
                ]
            )
        )

        XCTAssertEqual(store.messages.last?.text, "ABCD")
        XCTAssertEqual(store.resendCount, 1)
    }

    /// 补发语义：只补缺口、同 seq 幂等覆盖，最终正文长度必须等于按 seq 去重后的长度。
    func testResendGapOnlyKeepsTextLengthEqualToDeduped() {
        let store = SessionStore()
        store.startTurn(TurnStarted(projectId: "p1", turnId: "t1", sessionId: nil, messageId: nil, startedAt: nil))
        store.accept(delta(1, "好的，我先看一下仓库"))
        store.accept(delta(2, "的当前状态"))

        // 服务端按 fromSeq=2 补发 seq 3..5，且第 4 条与本地未持有内容无关，不得重复拼接
        store.apply(
            StreamResend(
                projectId: "p1",
                turnId: "t1",
                messageId: "m1",
                fromSeq: 2,
                deltas: [
                    StreamChunk(seq: 3, text: "，然后给出", kind: "text"),
                    StreamChunk(seq: 4, text: "最小改动方案。", kind: "text"),
                    StreamChunk(seq: 5, text: "全部完成。", kind: "text"),
                ]
            )
        )
        // 再次补发同样的 seq（服务端重放/重连抖动）：同 seq 覆盖写，不能变长
        store.apply(
            StreamResend(
                projectId: "p1",
                turnId: "t1",
                messageId: "m1",
                fromSeq: 2,
                truncated: true,
                deltas: [
                    StreamChunk(seq: 3, text: "，然后给出", kind: "text"),
                    StreamChunk(seq: 4, text: "最小改动方案。", kind: "text"),
                    StreamChunk(seq: 5, text: "全部完成。", kind: "text"),
                ]
            )
        )

        XCTAssertEqual(store.messages.last?.text, "好的，我先看一下仓库的当前状态，然后给出最小改动方案。全部完成。")
        XCTAssertEqual(store.messages.last?.text.count, 32)
        XCTAssertEqual(store.resendCount, 2)
    }

    /// 服务端补发的 truncated 字段要能被解码，缺省时为 false（兼容老服务端）。
    func testStreamResendDecodesTruncatedFlag() throws {
        let json = """
        {"type":"stream.resend","id":"f1","projectId":"p1","turnId":"t1","messageId":"m1","fromSeq":2,
         "truncated":true,
         "deltas":[{"seq":3,"text":"C","kind":"text"}]}
        """
        let resend = try JSONDecoder().decode(StreamResend.self, from: Data(json.utf8))
        XCTAssertTrue(resend.truncated)
        XCTAssertEqual(resend.deltas.count, 1)

        let legacy = """
        {"type":"stream.resend","id":"f2","projectId":"p1","turnId":"t1","messageId":"m1","fromSeq":2,
         "deltas":[]}
        """
        let old = try JSONDecoder().decode(StreamResend.self, from: Data(legacy.utf8))
        XCTAssertFalse(old.truncated)
    }

    /// 回归：同一 permissionId 重复投递只挂一次，且工具/权限事件不会串到别的轮次消息上。
    func testPermissionAttachedOnceAndNotLeakedIntoOtherTurns() throws {
        let store = SessionStore()
        store.startTurn(TurnStarted(projectId: "p1", turnId: "t1", sessionId: nil, messageId: nil, startedAt: nil))
        store.accept(delta(1, "第一轮"))

        let json = """
        {"permissionId":"perm-9","projectId":"p1","turnId":"t2","createdAt":1700000000,"deadlineAt":4102444800,
         "payload":{"kind":"confirm","title":"继续？","message":"","confirmLabel":"继续","cancelLabel":"取消","danger":false,"default":true}}
        """
        let request = try JSONDecoder().decode(UiRequest.self, from: Data(json.utf8))
        store.attachPermission(request)
        store.attachPermission(request)

        // t2 不是当前轮次：必须新开一条消息承载，不能挂到 t1 的消息上
        XCTAssertEqual(store.messages.filter { $0.permissionIds.contains("perm-9") }.count, 1)
        XCTAssertFalse(store.messages.first { $0.text == "第一轮" }?.permissionIds.contains("perm-9") ?? true)
    }

    /// 回归：JSON null 的 error 不是错误；以 pi 的 isError=false 判定成功（红叉误报）。
    func testToolEndWithNullErrorAndIsErrorFalseIsDone() {
        let store = SessionStore()
        store.startTurn(TurnStarted(projectId: "p1", turnId: "t1", sessionId: nil, messageId: nil, startedAt: nil))
        store.applyToolEvent(toolEnd(isError: .bool(false), error: .null))

        let run = try! XCTUnwrap(store.messages.last?.toolRuns.last)
        XCTAssertEqual(run.status, .done)
        XCTAssertEqual(run.detail, "ok", "detail 应提取 content[].text，而不是原始 JSON")
    }

    func testToolEndWithIsErrorTrueIsFailed() {
        let store = SessionStore()
        store.startTurn(TurnStarted(projectId: "p1", turnId: "t1", sessionId: nil, messageId: nil, startedAt: nil))
        store.applyToolEvent(toolEnd(isError: .bool(true), result: .object(["content": .array([.object(["type": .string("text"), "text": .string("boom")])])])))

        let run = try! XCTUnwrap(store.messages.last?.toolRuns.last)
        XCTAssertEqual(run.status, .failed)
        XCTAssertEqual(run.detail, "boom")
    }

    /// 老服务端只发 error：非 null 仍判失败，null 或缺省判成功。
    func testLegacyToolEndWithoutIsErrorFallsBackToErrorPresence() {
        let store = SessionStore()
        store.startTurn(TurnStarted(projectId: "p1", turnId: "t1", sessionId: nil, messageId: nil, startedAt: nil))
        store.applyToolEvent(toolEnd(error: .string("boom")))
        XCTAssertEqual(store.messages.last?.toolRuns.last?.status, .failed)

        store.applyToolEvent(toolEnd())
        XCTAssertEqual(store.messages.last?.toolRuns.last?.status, .done)
    }

    func testResultSummaryExtractsTextBlocksAndSkipsNonText() {
        let result = JSONValue.object([
            "content": .array([
                .object(["type": .string("text"), "text": .string("第一行")]),
                .object(["type": .string("image"), "data": .string("...")]),
                .object(["type": .string("text"), "text": .string("第二行")]),
            ])
        ])
        XCTAssertEqual(ToolSummarizer.resultSummary(result: result, error: .null), "第一行\n第二行")
    }

    private func toolEnd(
        isError: JSONValue? = nil,
        error: JSONValue? = nil,
        result: JSONValue? = nil
    ) -> EventMessage {
        var payload: [String: JSONValue] = [
            "toolCallId": "call-1",
            "name": "bash",
            "args": .object(["command": .string("cat README.md")]),
            "result": result ?? .object([
                "content": .array([.object(["type": .string("text"), "text": .string("ok")])])
            ]),
        ]
        if let isError { payload["isError"] = isError }
        if let error { payload["error"] = error }
        return EventMessage(
            projectId: "p1",
            turnId: "t1",
            event: BridgeEventName.toolEnd,
            payload: .object(payload)
        )
    }
}

@MainActor
final class PermissionCenterTests: XCTestCase {
    private func request(kindJSON: String, permissionId: String = "perm-1") throws -> UiRequest {
        let json = """
        {"permissionId":"\(permissionId)","projectId":"p1","turnId":"t1","createdAt":1700000000,"deadlineAt":4102444800,
         "payload":\(kindJSON)}
        """
        return try JSONDecoder().decode(UiRequest.self, from: Data(json.utf8))
    }

    func testSelectPayloadKeepsOptionsVerbatimAndConservativeDefault() throws {
        let ui = try request(kindJSON: """
        {"kind":"select","title":"选择分支","options":[{"value":"main","label":"main（覆盖远端）"},{"value":"feat","label":"feat"},{"value":"abort","label":"取消操作"}],"defaultIndex":2}
        """)

        guard case .select(let payload) = ui.payload else { return XCTFail("应为 select") }
        XCTAssertEqual(payload.options.map(\.label), ["main（覆盖远端）", "feat", "取消操作"])
        XCTAssertEqual(payload.defaultIndex, 2)
        let center = PermissionCenter()
        XCTAssertEqual(center.conservativeDefaultIndex(for: ui), 2)
    }

    func testConservativeIndexClampsOutOfRange() throws {
        let ui = try request(kindJSON: """
        {"kind":"select","title":"t","options":[{"value":"a","label":"a"}],"defaultIndex":9}
        """)
        guard case .select(let payload) = ui.payload else { return XCTFail("应为 select") }
        let center = PermissionCenter()
        XCTAssertEqual(center.conservativeDefaultIndex(for: ui), 0)
    }

    func testConfirmDefaultsToFalseWhenAbsent() throws {
        let ui = try request(kindJSON: #"{"kind":"confirm","title":"删除文件？","danger":true}"#)
        guard case .confirm(let payload) = ui.payload else { return XCTFail("应为 confirm") }
        XCTAssertFalse(payload.default)
        XCTAssertTrue(payload.danger)
    }

    func testInputAndEditorDefaults() throws {
        let input = try request(kindJSON: #"{"kind":"input","title":"分支名","placeholder":"请输入分支名","secret":false}"#)
        guard case .input(let inputPayload) = input.payload else { return XCTFail("应为 input") }
        XCTAssertEqual(inputPayload.placeholder, "请输入分支名")
        XCTAssertFalse(inputPayload.secret)

        let editor = try request(kindJSON: ##"{"kind":"editor","title":"提交说明","initialText":"# 在这里编辑提交说明\n","language":"markdown"}"##)
        guard case .editor(let editorPayload) = editor.payload else { return XCTFail("应为 editor") }
        XCTAssertEqual(editorPayload.initialText, "# 在这里编辑提交说明\n")
        XCTAssertEqual(editorPayload.language, .markdown)
    }

    func testDecisionAnswerObjectShape() {
        XCTAssertEqual(PermissionDecision.select(index: 2).answerObject, .object(["index": .number(2)]))
        XCTAssertEqual(PermissionDecision.confirm(true).answerObject, .object(["value": .bool(true)]))
        XCTAssertEqual(PermissionDecision.input("dev").answerObject, .object(["value": .string("dev")]))
        XCTAssertEqual(PermissionDecision.editor("msg").answerObject, .object(["text": .string("msg")]))
    }

    func testCenterEnqueuesAndResolvesByPermissionId() throws {
        let center = PermissionCenter()
        let ui = try request(kindJSON: #"{"kind":"confirm","title":"继续？"}"#)
        center.open(ui)

        XCTAssertEqual(center.pendingCards.count, 1)
        XCTAssertNotNil(center.card(for: "perm-1"))
        center.dismiss(permissionId: "perm-1")
        XCTAssertTrue(center.pendingCards.isEmpty)
    }
}

final class BackoffAndConfigTests: XCTestCase {
    func testBackoffGrowsAndStaysCapped() {
        let policy = BackoffPolicy(initial: 0.5, multiplier: 2, maximum: 8, jitter: 0)
        var previous: TimeInterval = 0
        for attempt in 1...10 {
            let delay = policy.delay(forAttempt: attempt)
            XCTAssertGreaterThanOrEqual(delay, previous)
            XCTAssertLessThanOrEqual(delay, policy.maximum)
            previous = delay
        }
        XCTAssertEqual(policy.delay(forAttempt: 1), 0.5)
        XCTAssertEqual(policy.delay(forAttempt: 30), 8)
    }

    func testLoadReadsTokenFromBaseDirectory() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("pimac-cfg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try "0123456789abcdef0123456789abcdef\n".write(to: base.appendingPathComponent("token"), atomically: true, encoding: .utf8)

        let configuration = try BridgeConfiguration.load(environment: ["PIMAC_BASE_DIR": base.path])
        XCTAssertEqual(configuration.token, "0123456789abcdef0123456789abcdef")
        XCTAssertEqual(configuration.baseURL.absoluteString, "http://127.0.0.1:8787")
        XCTAssertEqual(configuration.webSocketURL.absoluteString, "ws://127.0.0.1:8787/api/ws")
        XCTAssertFalse(configuration.maskedToken.contains("0123456789abcdef0123456789abcdef"))
        XCTAssertEqual(configuration.clientKind, "mac")
    }

    func testLoadFailsWhenTokenMissing() {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("pimac-cfg-empty-\(UUID().uuidString)")
        XCTAssertThrowsError(try BridgeConfiguration.load(environment: ["PIMAC_BASE_DIR": base.path]))
    }
}

final class ToolSummarizerTests: XCTestCase {
    func testBashSummaryUsesCommand() {
        let result = ToolSummarizer.summarize(name: "bash", args: .object(["command": .string("git status --short")]))
        XCTAssertEqual(result.summary, "git status --short")
    }

    func testReadAndWriteSummaries() {
        let read = ToolSummarizer.summarize(name: "read_file", args: .object(["path": .string("Sources/main.swift")]))
        XCTAssertEqual(read.summary, "读取 Sources/main.swift")

        let write = ToolSummarizer.summarize(name: "write_file", args: .object(["path": .string("a.txt"), "content": .string("12345")]))
        XCTAssertTrue(write.summary.contains("a.txt"))
        XCTAssertTrue(write.summary.contains("5"))
    }

    func testUnknownToolFallsBackToName() {
        let result = ToolSummarizer.summarize(name: "mystery_tool", args: nil)
        XCTAssertFalse(result.summary.isEmpty)
    }
}

final class MarkdownLiteTests: XCTestCase {
    func testSplitsHeadingsListsQuotesAndParagraphs() {
        let raw = """
        # 标题

        第一段 **粗体**

        - 项目一
        - 项目二

        3. 有序项
        4. 第二项

        > 引用一句
        """
        let segments = MarkdownLite.segments(from: raw)
        XCTAssertEqual(
            segments.map(\.kind),
            [.heading, .text, .listItem, .listItem, .listItem, .listItem, .quote]
        )
        XCTAssertEqual(segments.first?.level, 1)
        XCTAssertEqual(segments.first?.content, "标题")
        XCTAssertEqual(segments[2].marker, "•")
        XCTAssertEqual(segments[4].marker, "3.")
        XCTAssertEqual(segments.last?.content, "引用一句")
    }

    func testListContinuationJoinsSameItem() {
        let segments = MarkdownLite.segments(from: "- 第一行\n  第二行")
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments[0].kind, .listItem)
        XCTAssertEqual(segments[0].content, "第一行 第二行")
    }

    func testFencedCodeBlockKeepsLanguageAndRawContent() {
        let segments = MarkdownLite.segments(from: "```swift\nlet x = 1\n```")
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments[0].kind, .codeBlock)
        XCTAssertEqual(segments[0].language, "swift")
        XCTAssertEqual(segments[0].content, "let x = 1")
    }

    func testInlineSegmentsSplitCodeAndMath() {
        let pieces = MarkdownLite.inlineSegments(from: "看 `let x` 和 $a+b$ 以及 **粗**")
        XCTAssertEqual(pieces.map(\.kind), [.text, .inlineCode, .text, .math, .text])
        XCTAssertEqual(pieces[1].content, "let x")
        XCTAssertEqual(pieces[3].content, "$a+b$")
    }

    func testAttributedTextDropsInlineMarkersButKeepsLink() {
        let attributed = MarkdownLite.attributedText("**加粗** 与 [链接](https://example.com)")
        XCTAssertEqual(String(attributed.characters), "加粗 与 链接")
        XCTAssertEqual(attributed.runs.compactMap(\.link).first?.absoluteString, "https://example.com")
    }

    func testPlainTextStripsBlockAndInlineMarkers() {
        let plain = MarkdownLite.plainText("# 标题\n\n- 一\n\n> 引用\n\n`code`")
        XCTAssertEqual(plain, "标题\n• 一\n引用\ncode")
    }
}

final class JSONValueTests: XCTestCase {
    func testDecodeNestedPayload() throws {
        let json = #"{"a":[1,"x",true,null],"b":{"c":2.5}}"#
        let value = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        XCTAssertEqual(value["b"]?["c"]?.doubleValue, 2.5)
        XCTAssertEqual(value["a"]?.arrayValue?[1].stringValue, "x")
    }

    func testRoundTripEncode() throws {
        let value: JSONValue = .object(["k": .array([.string("v"), .bool(false)])])
        let data = try JSONEncoder().encode(value)
        let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
        XCTAssertEqual(decoded, value)
    }
}

/// 回归：PiCore 重启（项目列表暂时为空）或重复选中同一项目时，
/// 不能把正在显示/输出的会话清掉。
final class ConversationPresentationTests: XCTestCase {
    func testKeepsConversationVisibleWhenProjectListIsEmpty() {
        XCTAssertTrue(ConversationPresentation.shouldShowConversation(
            hasSelectedProject: false, sessionId: "s1", messageCount: 0, isStreaming: false
        ), "有 sessionId 时即使项目列表为空也必须继续显示会话")
        XCTAssertTrue(ConversationPresentation.shouldShowConversation(
            hasSelectedProject: false, sessionId: nil, messageCount: 2, isStreaming: false
        ), "已有消息时不能切到空状态页")
        XCTAssertTrue(ConversationPresentation.shouldShowConversation(
            hasSelectedProject: false, sessionId: nil, messageCount: 0, isStreaming: true
        ), "流式输出中不能切到空状态页")
        XCTAssertTrue(ConversationPresentation.shouldShowConversation(
            hasSelectedProject: true, sessionId: nil, messageCount: 0, isStreaming: false
        ), "正常选中项目时始终显示会话区")
        XCTAssertFalse(ConversationPresentation.shouldShowConversation(
            hasSelectedProject: false, sessionId: nil, messageCount: 0, isStreaming: false
        ), "确实没有任何上下文时才显示空状态页")
    }

    func testOnlyDifferentProjectResetsSession() {
        XCTAssertFalse(ConversationPresentation.shouldResetSession(
            currentProjectId: "p1", targetProjectId: "p1"
        ), "重复选中同一项目不得 reset 当前会话")
        XCTAssertTrue(ConversationPresentation.shouldResetSession(
            currentProjectId: "p1", targetProjectId: "p2"
        ), "切换项目必须 reset")
        XCTAssertTrue(ConversationPresentation.shouldResetSession(
            currentProjectId: nil, targetProjectId: "p1"
        ), "首次选中项目需要 reset")
    }
}
