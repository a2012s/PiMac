import Foundation

/// 等待 `URLSessionWebSocketTask` 真正进入 open 状态。
///
/// 背景：`resume()` 之后立刻调用 async 版 `send` / `receive`，在 macOS 上会以
/// "Socket is not connected" 立刻失败（连接仍在 TCP/WS 握手中）。因此桥接客户端
/// 必须在 `didOpenWithProtocol` 回调之后再发 hello，否则握手必然失败。
final class WebSocketOpenCenter: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {

    final class Gate {
        var opened = false
        var error: Error?
        var waiter: CheckedContinuation<Void, Error>?
    }

    private let lock = NSLock()
    private var gates: [Int: Gate] = [:]

    /// 连接关闭 / 取消时统一唤醒等待者，避免 continuation 悬挂。
    func detach(taskIdentifier: Int, error: Error? = nil) {
        lock.lock()
        let gate = gates.removeValue(forKey: taskIdentifier)
        let waiter = gate?.waiter
        gate?.waiter = nil
        if let gate, let error {
            gate.error = error
        }
        lock.unlock()
        if let waiter {
            if let error {
                waiter.resume(throwing: error)
            } else {
                waiter.resume(throwing: BridgeFailure(code: "WS_CLOSED", message: "连接已关闭。"))
            }
        }
    }

    func waitOpen(taskIdentifier: Int, timeout: TimeInterval) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await self.waitGate(taskIdentifier) }
            group.addTask {
                let seconds = max(timeout, 0.2)
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                let failure = BridgeFailure(code: "WS_OPEN_TIMEOUT", message: "WebSocket 未能在 \(String(format: "%.1f", seconds))s 内进入打开状态。")
                self.failGate(taskIdentifier, error: failure)
                throw failure
            }
            do {
                try await group.next()
                group.cancelAll()
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }

    private func waitGate(_ taskIdentifier: Int) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            let gate = gates[taskIdentifier] ?? Gate()
            gates[taskIdentifier] = gate
            if gate.opened {
                lock.unlock()
                continuation.resume()
                return
            }
            if let error = gate.error {
                lock.unlock()
                continuation.resume(throwing: error)
                return
            }
            gate.waiter = continuation
            lock.unlock()
        }
    }

    private func failGate(_ taskIdentifier: Int, error: Error) {
        lock.lock()
        let gate = gates[taskIdentifier]
        let waiter = gate?.waiter
        gate?.waiter = nil
        if let gate {
            gate.error = error
        }
        lock.unlock()
        waiter?.resume(throwing: error)
    }

    private func resolve(taskIdentifier: Int, error: Error?) {
        lock.lock()
        let gate = gates[taskIdentifier] ?? Gate()
        gates[taskIdentifier] = gate
        let waiter = gate.waiter
        gate.waiter = nil
        if let error {
            gate.error = error
        } else {
            gate.opened = true
        }
        lock.unlock()
        if let waiter {
            if let error {
                waiter.resume(throwing: error)
            } else {
                waiter.resume()
            }
        }
    }

    // MARK: - URLSessionWebSocketDelegate

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        resolve(taskIdentifier: webSocketTask.taskIdentifier, error: nil)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        resolve(
            taskIdentifier: webSocketTask.taskIdentifier,
            error: BridgeFailure(code: "WS_CLOSED", message: "握手中连接被关闭（code=\(closeCode.rawValue)）。")
        )
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        // 系统文案是英文的 "Could not connect to the server."，直接透出无法判断是哪一端的问题；
        // 保留原文放在括号里，前半句说明失败的是「连 PiCore」这一步。
        resolve(
            taskIdentifier: task.taskIdentifier,
            error: BridgeFailure(
                code: "WS_ERROR",
                message: "连不上 PiCore 后端（\(error.localizedDescription)）。请确认 PiCore 正在 \(task.originalRequest?.url?.host ?? "127.0.0.1") 上监听。"
            )
        )
    }
}
