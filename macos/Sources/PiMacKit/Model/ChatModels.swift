import Foundation

// MARK: - 会话视图模型（纯数据，不含任何 UI 依赖）

public enum ChatRole: String, Sendable {
    case user
    case assistant
    case system
}

public enum ChatStatus: String, Sendable {
    case streaming
    case done
    case aborted
    case failed
}

/// 一次工具调用的折叠展示数据。
public struct ToolRunGroup: Sendable, Equatable, Identifiable {
    public let toolCallId: String
    public let name: String
    public var summary: String
    public var detail: String?
    public var status: ChatStatus
    public var startedAt: Double?

    public var id: String { toolCallId }

    public init(
        toolCallId: String,
        name: String,
        summary: String,
        detail: String? = nil,
        status: ChatStatus = .streaming,
        startedAt: Double? = nil
    ) {
        self.toolCallId = toolCallId
        self.name = name
        self.summary = summary
        self.detail = detail
        self.status = status
        self.startedAt = startedAt
    }
}

/// 一条聊天消息。转录以磁盘 `.jsonl` 为权威，这里只是渲染层重建结果。
public struct ChatMessage: Sendable, Equatable, Identifiable {
    public let messageId: String
    public var role: ChatRole
    public var text: String
    public var thinking: String
    public var toolRuns: [ToolRunGroup]
    public var status: ChatStatus
    public var createdAt: Double?
    /// 该消息上挂的权限请求（权限卡就地展示在会话里，不弹模态）。
    public var permissionIds: [String]
    /// 这条 assistant 消息的 token 用量与模型（来自 `usage.message` 帧，可缺失）。
    public var usage: TokenUsage?
    public var model: String?

    public var id: String { messageId }

    public init(
        messageId: String,
        role: ChatRole,
        text: String = "",
        thinking: String = "",
        toolRuns: [ToolRunGroup] = [],
        status: ChatStatus = .streaming,
        createdAt: Double? = nil,
        permissionIds: [String] = [],
        usage: TokenUsage? = nil,
        model: String? = nil
    ) {
        self.messageId = messageId
        self.role = role
        self.text = text
        self.thinking = thinking
        self.toolRuns = toolRuns
        self.status = status
        self.createdAt = createdAt
        self.permissionIds = permissionIds
        self.usage = usage
        self.model = model
    }

    public var isEmpty: Bool {
        text.isEmpty && thinking.isEmpty && toolRuns.isEmpty && permissionIds.isEmpty
    }
}

// MARK: - 本地规则摘要（工具调用折叠行的副标题）

/// 工具调用摘要：优先走本地规则表，规则覆盖不到的再退化成紧凑 JSON。
/// 对应 IMPLEMENTATION_PLAN 里"折叠摘要文案由本地规则决定，不请求服务端"。
public enum ToolSummarizer {
    public static func summarize(name: String, args: JSONValue?) -> (summary: String, detail: String?) {
        let object = args?.objectValue ?? [:]
        let tool = name.lowercased()

        func firstString(_ keys: [String]) -> String? {
            for key in keys {
                if let value = object[key]?.stringValue, !value.isEmpty { return value }
            }
            return nil
        }

        switch tool {
        case "bash", "shell", "run", "exec", "terminal":
            if let command = firstString(["command", "cmd", "script"]) {
                return (oneLine(command, limit: 120), command)
            }
        case "read", "read_file", "view", "open":
            if let path = firstString(["path", "file_path", "filePath", "filename"]) {
                return ("读取 \(path)", nil)
            }
        case "write", "create", "write_file", "save":
            if let path = firstString(["path", "file_path", "filePath", "filename"]) {
                let size = object["content"]?.stringValue?.count ?? 0
                return ("写入 \(path)" + (size > 0 ? "（\(size) 字符）" : ""), nil)
            }
        case "edit", "str_replace", "apply_patch", "patch", "multiedit":
            if let path = firstString(["path", "file_path", "filePath", "filename"]) {
                return ("编辑 \(path)", nil)
            }
        case "grep", "search", "ripgrep", "find":
            if let pattern = firstString(["pattern", "query", "regex"]) {
                let scope = firstString(["path", "glob", "dir"]) ?? "工作区"
                return ("搜索 “\(pattern)” · \(scope)", nil)
            }
        case "ls", "list", "list_dir":
            return ("列出 \(firstString(["path", "dir"]) ?? "工作区")", nil)
        case "web_search", "fetch", "web_fetch", "browser":
            if let url = firstString(["url", "query"]) {
                return ("访问 \(url)", nil)
            }
        case "todo", "todo_write":
            return ("更新任务清单", nil)
        default:
            break
        }

        let fallback = args?.compactDescription(limit: 100) ?? "无参数"
        return ("\(name) · \(fallback)", nil)
    }

    public static func resultSummary(result: JSONValue?, error: JSONValue?) -> String? {
        if let error, !error.isNull {
            return "错误：" + error.compactDescription(limit: 200)
        }
        guard let result, !result.isNull else { return nil }
        if let text = textContent(from: result), !text.isEmpty {
            return truncated(text, limit: 2000)
        }
        return result.compactDescription(limit: 120)
    }

    /// 从 pi 的工具结果里提取可读文本：`{content:[{type:"text",text:...}]}` 或裸字符串/数组。
    private static func textContent(from result: JSONValue) -> String? {
        if let text = result.stringValue { return text }
        let blocks: [JSONValue]
        if let array = result.arrayValue {
            blocks = array
        } else if let content = result["content"] {
            if let text = content.stringValue { return text }
            guard let array = content.arrayValue else { return nil }
            blocks = array
        } else {
            return nil
        }
        let texts = blocks.compactMap { block -> String? in
            if let text = block.stringValue { return text }
            guard let object = block.objectValue else { return nil }
            let type = object["type"]?.stringValue ?? "text"
            guard type == "text" || type == "output_text" else { return nil }
            return object["text"]?.stringValue
        }
        guard !texts.isEmpty else { return nil }
        return texts.joined(separator: "\n")
    }

    private static func truncated(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let end = text.index(text.startIndex, offsetBy: limit)
        return String(text[..<end]) + "…"
    }

    private static func oneLine(_ text: String, limit: Int) -> String {
        let flattened = text
            .replacingOccurrences(of: "\n", with: " ⏎ ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if flattened.count <= limit { return flattened }
        let end = flattened.index(flattened.startIndex, offsetBy: limit)
        return String(flattened[..<end]) + "…"
    }
}

// MARK: - Markdown 轻量分段（数学公式降级为等宽源码）

public struct MarkdownSegment: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable {
        case text
        case inlineCode
        case codeBlock
        case math
    }

    public let id: Int
    public let kind: Kind
    public let content: String
    public let language: String?

    public init(id: Int, kind: Kind, content: String, language: String? = nil) {
        self.id = id
        self.kind = kind
        self.content = content
        self.language = language
    }
}

/// 基础 Markdown 切分器：
/// - 围栏代码块原样保留（等宽）
/// - `$...$` / `$$...$$` 数学公式**不解析**，降级为等宽纯文本（v0.1 不引入 KaTeX）
/// - 其余文本交给 `AttributedString(markdown:)` 处理行内样式
public enum MarkdownLite {
    public static func segments(from raw: String) -> [MarkdownSegment] {
        var result: [MarkdownSegment] = []
        var index = 0
        var buffer = ""
        var counter = 0

        func flushBuffer() {
            guard !buffer.isEmpty else { return }
            for segment in inlineSegments(from: buffer, startId: counter) {
                result.append(segment)
                counter += 1
            }
            buffer = ""
        }

        let lines = raw.components(separatedBy: "\n")
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                flushBuffer()
                let language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                index += 1
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    if candidate.hasPrefix("```") { break }
                    code.append(lines[index])
                    index += 1
                }
                if index < lines.count { index += 1 }
                result.append(
                    MarkdownSegment(
                        id: counter,
                        kind: .codeBlock,
                        content: code.joined(separator: "\n"),
                        language: language.isEmpty ? nil : language
                    )
                )
                counter += 1
                continue
            }
            buffer += (buffer.isEmpty ? "" : "\n") + line
            index += 1
        }
        flushBuffer()
        return result
    }

    private static func inlineSegments(from text: String, startId: Int) -> [MarkdownSegment] {
        var segments: [MarkdownSegment] = []
        var buffer = ""
        var cursor = text.startIndex
        var id = startId

        func flushText() {
            guard !buffer.isEmpty else { return }
            segments.append(MarkdownSegment(id: id, kind: .text, content: buffer))
            id += 1
            buffer = ""
        }

        while cursor < text.endIndex {
            let character = text[cursor]
            if character == "$" {
                // 行内公式 $...$ 与块级 $$...$$
                let isDouble = text[text.index(after: cursor)...].hasPrefix("$")
                let openLength = isDouble ? 2 : 1
                let bodyStart = text.index(cursor, offsetBy: openLength)
                if let range = findClosingDollar(in: text, from: bodyStart, double: isDouble) {
                    flushText()
                    let content = String(text[bodyStart..<range.lowerBound])
                    segments.append(
                        MarkdownSegment(
                            id: id,
                            kind: .math,
                            content: isDouble ? "$$\(content)$$" : "$\(content)$"
                        )
                    )
                    id += 1
                    cursor = range.upperBound
                    continue
                }
            }
            buffer.append(character)
            cursor = text.index(after: cursor)
        }
        flushText()
        return segments
    }

    private static func findClosingDollar(in text: String, from start: String.Index, double: Bool) -> Range<String.Index>? {
        var cursor = start
        while cursor < text.endIndex {
            if text[cursor] == "$" {
                if double {
                    let next = text.index(after: cursor)
                    if next < text.endIndex, text[next] == "$" {
                        return cursor..<text.index(after: next)
                    }
                } else {
                    return cursor..<text.index(after: cursor)
                }
            }
            if text[cursor] == "\n" { return nil }
            cursor = text.index(after: cursor)
        }
        return nil
    }

    /// 行内文本 → AttributedString（解析失败时退化为纯文本，绝不吞内容）。
    public static func attributedText(_ raw: String) -> AttributedString {
        if let parsed = try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .full,
                failurePolicy: .returnPartiallyParsedIfPossible
            )
        ) {
            return parsed
        }
        return AttributedString(raw)
    }

    /// 取纯文本正文（用于通知摘要、复制等场景）。
    public static func plainText(_ raw: String) -> String {
        let pieces = segments(from: raw).map { segment -> String in
            switch segment.kind {
            case .codeBlock, .math, .inlineCode, .text: return segment.content
            }
        }
        return pieces.joined(separator: "\n")
    }
}
