import XCTest
@testable import PiMacKit

/// 检查点回退遇到「工作区有未提交改动」的二次确认链路测试。
///
/// 服务端在这条路径上返回 409 (`GIT_WORKTREE_DIRTY`) 而不是错误：若客户端把 409 当普通
/// 失败，用户就永远拿不到「覆盖并恢复」的入口，回退功能等于不可用；若客户端不带
/// `force` 重试，用户点了确认也还是失败。这三点（识别 409 / 保留待覆盖清单 /
/// 带 force 重发）都用 stub 网络验证，不需要起真 picore。
@MainActor
final class WorkspaceCheckpointConflictTests: XCTestCase {

    // MARK: - Stub 网络

    private final class StubURLProtocol: URLProtocol {
        nonisolated(unsafe) static var handler: ((URLRequest, Data) -> (Int, String))?

        /// 记录收到的 DELETE 请求（"方法 + 路径 + query"），用来断言删除走对了路由与参数。
        nonisolated(unsafe) static var deleteRequests: [String] = []

        /// 回退成功时服务端报的未跟踪文件数量（nil 表示老服务端不带这个字段）。
        nonisolated(unsafe) static var restoreUntrackedCount: Int?

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let body = Self.bodyData(of: request)
            RestoreRecorder.shared.record(path: request.url?.path ?? "", body: body)
            if request.httpMethod == "DELETE" {
                let url = request.url
                Self.deleteRequests.append("\(url?.path ?? "")?\(url?.query ?? "")")
            }
            let (status, payload) = Self.handler?(request, body) ?? (500, "{}")
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(payload.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}

        /// URLSession 会把请求体转成 stream，`httpBody` 这时候是 nil。
        private static func bodyData(of request: URLRequest) -> Data {
            if let body = request.httpBody { return body }
            guard let stream = request.httpBodyStream else { return Data() }
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
            return data
        }
    }

    /// handler 在 URLProtocol 里没法捕获用例状态，用单例收集回退请求体。
    private final class RestoreRecorder: @unchecked Sendable {
        static let shared = RestoreRecorder()
        private let lock = NSLock()
        private var restoreBodies: [Data] = []

        func record(path: String, body: Data) {
            guard path == "/api/checkpoints/restore" else { return }
            lock.lock()
            restoreBodies.append(body)
            lock.unlock()
        }

        var bodies: [Data] {
            lock.lock()
            defer { lock.unlock() }
            return restoreBodies
        }

        func reset() {
            lock.lock()
            restoreBodies = []
            lock.unlock()
        }
    }

    // MARK: - 固件

    private func makeStore() async -> WorkspaceStore {
        RestoreRecorder.shared.reset()
        StubURLProtocol.deleteRequests = []
        StubURLProtocol.restoreUntrackedCount = nil
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let client = PiCoreHTTPClient(
            baseURL: URL(string: "http://127.0.0.1:8787")!,
            token: "t0",
            session: URLSession(configuration: config)
        )
        StubURLProtocol.handler = { request, body in
            switch request.url?.path ?? "" {
            case "/api/projects":
                return (200, #"{"items":[{"projectId":"proj-a","name":"A","path":"/tmp/a"}]}"#)
            case "/api/git/changes":
                return (200, #"{"files":[]}"#)
            case "/api/checkpoints":
                return (200, #"{"projectId":"proj-a","checkpoints":[]}"#)
            case "/api/checkpoints/ck-1" where request.httpMethod == "DELETE":
                return (200, #"{"projectId":"proj-a","checkpointId":"ck-1","deleted":true}"#)
            case "/api/checkpoints/restore":
                // 不带 force 一律 409，带 force 才放行：与服务端 checkpoint_restore 一致。
                let forced = String(decoding: body, as: UTF8.self).contains("\"force\":true")
                if forced {
                    // 未跟踪文件不进快照、回退也不删，服务端用 untrackedCount 报个数；
                    // nil 时按老服务端处理（响应里不带这两个字段）。
                    let untracked = StubURLProtocol.restoreUntrackedCount.map {
                        #","untracked":["notes.md"],"untrackedCount":\#($0)"#
                    } ?? ""
                    return (200, #"{"projectId":"proj-a","checkpointId":"ck-1","commit":"abc1234","removed":2\#(untracked)}"#)
                }
                let json = #"""
                {"error":{"code":"GIT_WORKTREE_DIRTY","message":"工作区有未提交改动","details":{"checkpointId":"ck-1","count":2,"paths":["Sources/a.swift","web/src/b.ts"]}}}
                """#
                return (409, json)
            default:
                return (200, "{}")
            }
        }
        let store = WorkspaceStore()
        store.configure(client: client)
        await store.refreshProjects()
        return store
    }

    private func checkpoint() -> CheckpointRecord {
        CheckpointRecord(checkpointId: "ck-1", commit: "abc1234", createdAt: 1, label: "turn 1")
    }

    // MARK: - 用例

    func testDirtyWorktreeBecomesPendingConflictNotError() async throws {
        let store = await makeStore()

        let restored = await store.restoreCheckpoint(checkpoint())

        XCTAssertFalse(restored, "409 时不能当作恢复成功")
        let conflict = try XCTUnwrap(store.restoreConflict, "409 必须落到待确认冲突，供 UI 弹二次确认")
        XCTAssertEqual(conflict.checkpoint.checkpointId, "ck-1")
        XCTAssertEqual(conflict.paths, ["Sources/a.swift", "web/src/b.ts"])
        XCTAssertEqual(conflict.count, 2)
        XCTAssertNil(store.lastChangesError, "可确认的冲突不该同时报错，否则界面两条提示打架")
        XCTAssertFalse(store.isChangesActionBusy)
    }

    func testConfirmRetriesWithForceAndClearsConflict() async throws {
        let store = await makeStore()
        _ = await store.restoreCheckpoint(checkpoint())
        XCTAssertNotNil(store.restoreConflict)

        let confirmed = await store.confirmRestoreConflict()

        XCTAssertTrue(confirmed, "用户确认覆盖后应当恢复成功")
        XCTAssertNil(store.restoreConflict, "成功后必须清掉待确认状态，否则弹窗不关")
        XCTAssertNil(store.lastChangesError)

        let bodies = RestoreRecorder.shared.bodies
        XCTAssertEqual(bodies.count, 2)
        let retry = String(decoding: bodies[1], as: UTF8.self)
        XCTAssertTrue(retry.contains("\"force\":true"), "重试必须显式带 force，否则服务端还是拒")
        XCTAssertTrue(retry.contains("\"checkpointId\":\"ck-1\""))
    }

    func testClearConflictDropsPendingWithoutRestoring() async throws {
        let store = await makeStore()
        _ = await store.restoreCheckpoint(checkpoint())
        XCTAssertNotNil(store.restoreConflict)

        store.clearRestoreConflict()

        XCTAssertNil(store.restoreConflict)
        XCTAssertEqual(RestoreRecorder.shared.bodies.count, 1, "取消不该触发第二次回退")
    }

    func testDeleteCheckpointHitsDeleteRouteWithProjectId() async throws {
        let store = await makeStore()

        let deleted = await store.deleteCheckpoint(checkpoint())

        XCTAssertTrue(deleted, "服务端 200 deleted=true 时应当返回成功")
        XCTAssertNil(store.lastChangesError)
        XCTAssertFalse(store.isChangesActionBusy, "结束时必须清掉 in-flight，否则后续动作全被挡住")
        XCTAssertEqual(
            StubURLProtocol.deleteRequests,
            ["/api/checkpoints/ck-1?projectId=proj-a"],
            "删除必须走 DELETE /api/checkpoints/{id} 并带上 projectId，否则服务端无法定位项目"
        )
        XCTAssertTrue(RestoreRecorder.shared.bodies.isEmpty, "删除不该触发任何 restore 请求")
    }

    func testDeleteCheckpointFailureReportsErrorWithoutClearingList() async throws {
        let store = await makeStore()
        StubURLProtocol.handler = { request, _ in
            switch request.url?.path ?? "" {
            case "/api/projects":
                return (200, #"{"items":[{"projectId":"proj-a","name":"A","path":"/tmp/a"}]}"#)
            case "/api/checkpoints":
                return (200, #"{"projectId":"proj-a","checkpoints":[]}"#)
            case "/api/checkpoints/ck-1":
                return (500, #"{"error":{"code":"INTERNAL_ERROR","message":"删除检查点失败"}}"#)
            default:
                return (200, "{}")
            }
        }
        await store.refreshProjects()

        let deleted = await store.deleteCheckpoint(checkpoint())

        XCTAssertFalse(deleted, "服务端报错时不能假装删成功")
        XCTAssertNotNil(store.lastChangesError, "失败必须给出可见提示，否则用户点了没反应")
        XCTAssertFalse(store.isChangesActionBusy)
    }

    func testRestoreRecordsUntrackedCount() async throws {
        let store = await makeStore()
        StubURLProtocol.restoreUntrackedCount = 3

        _ = await store.restoreCheckpoint(checkpoint())
        _ = await store.confirmRestoreConflict()

        // 快照外的未跟踪文件回退后仍在原地，界面必须如实报个数，
        // 否则用户会以为工作树已被完整还原到快照那一刻。
        XCTAssertEqual(store.lastRestoreUntrackedCount, 3)
    }

    func testRestoreWithoutUntrackedFieldFallsBackToZero() async throws {
        let store = await makeStore()

        _ = await store.restoreCheckpoint(checkpoint())
        _ = await store.confirmRestoreConflict()

        // 老服务端不带 untrackedCount 时不能把上一轮的数字留在界面上。
        XCTAssertEqual(store.lastRestoreUntrackedCount, 0)
    }

    func testSwitchingProjectDropsStaleConflict() async throws {
        let store = await makeStore()
        _ = await store.restoreCheckpoint(checkpoint())
        XCTAssertNotNil(store.restoreConflict)

        // 冲突绑定在项目上：切走之后旧的待确认状态必须失效，否则可能在另一个项目里点「覆盖」。
        store.selectedProjectId = "proj-b"

        XCTAssertNil(store.restoreConflict)
    }
}
