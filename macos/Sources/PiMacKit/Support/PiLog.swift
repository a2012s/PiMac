import Foundation

/// 轻量日志：同时写 stderr（便于 `swift run` 时直接在终端观察握手/重连/流式过程）。
/// 不记录 token 明文，只允许记录 token 文件路径。
public enum PiLog {
    public static let verbose: Bool = {
        ProcessInfo.processInfo.environment["PIMAC_VERBOSE"] != "0"
    }()

    private static let lock = NSLock()

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    public static func info(_ message: String, _ category: String = "app") {
        write("INFO", category, message)
    }

    public static func warn(_ message: String, _ category: String = "app") {
        write("WARN", category, message)
    }

    public static func error(_ message: String, _ category: String = "app") {
        write("ERROR", category, message)
    }

    private static func write(_ level: String, _ category: String, _ message: String) {
        guard verbose else { return }
        let stamp = formatter.string(from: Date())
        let line = "[\(stamp)] \(level) [\(category)] \(message)\n"
        lock.lock()
        defer { lock.unlock() }
        if let data = line.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }
}

/// 统一错误体：HTTP `{"error": {...}}` 与 WS `{"type":"error","error":{...}}` 共用。
public struct BridgeErrorBody: Decodable, Sendable, Equatable {
    public let code: String
    public let message: String
    public let details: JSONValue?
    public let retryable: Bool?

    public init(code: String, message: String, details: JSONValue? = nil, retryable: Bool? = nil) {
        self.code = code
        self.message = message
        self.details = details
        self.retryable = retryable
    }
}

/// Bridge 层错误（协议错误体 + 传输层错误统一到这里）。
public struct BridgeFailure: Error, LocalizedError, Sendable, Equatable {
    public var code: String
    public var message: String
    public var details: JSONValue?

    public init(code: String, message: String, details: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.details = details
    }

    public init(body: BridgeErrorBody) {
        self.code = body.code
        self.message = body.message
        self.details = body.details
    }

    public var errorDescription: String? { "\(code)：\(message)" }

    public static let notConnected = BridgeFailure(code: "BRIDGE_NOT_CONNECTED", message: "尚未与 PiCore 建立 WebSocket 连接。")
    public static let handshakeTimeout = BridgeFailure(code: "RPC_TIMEOUT", message: "握手超时：10 秒内未收到 hello.ack。")
    public static let protocolMismatch = BridgeFailure(code: "PROTOCOL_VERSION_UNSUPPORTED", message: "PiCore 协议版本不受支持。")
}
