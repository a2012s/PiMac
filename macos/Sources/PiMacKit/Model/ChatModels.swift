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
    /// 用户消息的来源键（`mac` / `pwa` / `cli` / `api` / `unknown`），仅 user 消息有值。
    public var origin: String?
    /// 来源展示名（「本机」「手机」或配对设备名），仅 user 消息有值。
    public var originLabel: String?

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
        model: String? = nil,
        origin: String? = nil,
        originLabel: String? = nil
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
        self.origin = origin
        self.originLabel = originLabel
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

// MARK: - Markdown 轻量分段（块级结构 + 行内样式，数学公式降级为等宽源码）

public struct MarkdownSegment: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable {
        /// 段落（内容里仍可含行内 Markdown）。
        case text
        /// 行内代码，由 `MarkdownLite.inlineSegments` 产出。
        case inlineCode
        /// 围栏代码块。
        case codeBlock
        /// `$...$` / `$$...$$` 数学公式（不解析，降级为等宽源码）。
        case math
        /// 标题，`level` 为 1...6。
        case heading
        /// 列表项，`marker` 为符号、`indent` 为嵌套层级。
        case listItem
        /// 引用块。
        case quote
    }

    public let id: Int
    public let kind: Kind
    public let content: String
    public let language: String?
    /// 标题级别（1...6），仅 `.heading` 使用。
    public let level: Int?
    /// 列表项符号（如 `•`、`3.`），仅 `.listItem` 使用。
    public let marker: String?
    /// 列表嵌套层级（0 起），仅 `.listItem` 使用。
    public let indent: Int

    public init(
        id: Int,
        kind: Kind,
        content: String,
        language: String? = nil,
        level: Int? = nil,
        marker: String? = nil,
        indent: Int = 0
    ) {
        self.id = id
        self.kind = kind
        self.content = content
        self.language = language
        self.level = level
        self.marker = marker
        self.indent = indent
    }
}

/// 基础 Markdown 切分器（不引入 WebView / KaTeX / 第三方渲染库）：
/// - 块级：标题、无序/有序列表、引用、段落、围栏代码块
/// - 行内：粗体/斜体/删除线/链接交给 `AttributedString(markdown:)`；
///   行内代码单独切出，供视图层用等宽字体渲染
/// - `$...$` / `$$...$$` 数学公式**不解析**，降级为等宽纯文本
///
/// 为什么不用 `AttributedString(markdown:)` 直接吃整段文本：它会把块级元素
/// 合并成一条没有分隔符的字符串（`# A` + `- B` 变成 `AB`），SwiftUI `Text`
/// 也不渲染块级 presentationIntent。所以块级结构必须由这里切分。
public enum MarkdownLite {
    public static func segments(from raw: String) -> [MarkdownSegment] {
        var result: [MarkdownSegment] = []
        var nextId = 0
        let lines = raw.components(separatedBy: "\n")
        var index = 0

        func append(
            _ kind: MarkdownSegment.Kind,
            _ content: String,
            language: String? = nil,
            level: Int? = nil,
            marker: String? = nil,
            indent: Int = 0
        ) {
            result.append(
                MarkdownSegment(
                    id: nextId,
                    kind: kind,
                    content: content,
                    language: language,
                    level: level,
                    marker: marker,
                    indent: indent
                )
            )
            nextId += 1
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                index += 1
                continue
            }

            // 围栏代码块：``` 或 ~~~，语言标识取开围栏后面的第一个词。
            if let fence = fenceMarker(trimmed) {
                let language = String(trimmed.dropFirst(fence.count))
                    .trimmingCharacters(in: .whitespaces)
                    .components(separatedBy: .whitespaces)
                    .first
                var code: [String] = []
                index += 1
                while index < lines.count {
                    if lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                        index += 1
                        break
                    }
                    code.append(lines[index])
                    index += 1
                }
                append(.codeBlock, code.joined(separator: "\n"), language: language?.isEmpty == false ? language : nil)
                continue
            }

            // ATX 标题：`#` ~ `######` + 空格 + 内容，行尾 `#` 视为装饰。
            if let heading = headingContent(trimmed) {
                append(.heading, heading.content, level: heading.level)
                index += 1
                continue
            }

            // 引用：连续 `>` 行合成一个引用块（嵌套层级折叠为同一块）。
            if trimmed.hasPrefix(">") {
                var quote: [String] = []
                while index < lines.count {
                    var body = lines[index].trimmingCharacters(in: .whitespaces)
                    guard body.hasPrefix(">") else { break }
                    while body.hasPrefix(">") {
                        body.removeFirst()
                        if body.hasPrefix(" ") { body.removeFirst() }
                    }
                    quote.append(body)
                    index += 1
                }
                append(.quote, quote.joined(separator: "\n"))
                continue
            }

            // 无序 / 有序列表项；后续缩进行视为同一项的续行。
            if let item = listItem(from: line) {
                var content = item.content
                index += 1
                while index < lines.count {
                    let continuation = lines[index]
                    let trimmedContinuation = continuation.trimmingCharacters(in: .whitespaces)
                    let indented = continuation.first == " " || continuation.first == "\t"
                    guard !trimmedContinuation.isEmpty, indented, !isBlockStart(continuation) else { break }
                    content += " " + trimmedContinuation
                    index += 1
                }
                append(.listItem, content, marker: item.marker, indent: item.indent)
                continue
            }

            // 段落：吃到空行或下一个块级结构为止。
            var paragraph: [String] = []
            while index < lines.count {
                let candidate = lines[index]
                if candidate.trimmingCharacters(in: .whitespaces).isEmpty { break }
                if isBlockStart(candidate) { break }
                paragraph.append(candidate.trimmingCharacters(in: .whitespaces))
                index += 1
            }
            append(.text, paragraph.joined(separator: "\n"))
        }
        return result
    }

    /// 行内切分：返回 `.text` / `.inlineCode` / `.math` 片段，id 从 0 递增。
    /// 视图层拿到块级段落后再调用它，避免在 Kit 里依赖任何 UI 框架。
    public static func inlineSegments(from text: String) -> [MarkdownSegment] {
        inlineSegments(from: text, startId: 0)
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

            // 行内代码：只在反引号数量完全匹配时闭合，未闭合则退化为普通文本。
            if character == "`" {
                let length = backtickRun(in: text, at: cursor)
                let bodyStart = text.index(cursor, offsetBy: length)
                if let close = findClosingBackticks(in: text, from: bodyStart, length: length) {
                    flushText()
                    var content = String(text[bodyStart..<close.lowerBound])
                    // CommonMark：内容两端各有一个空格、且并非全空格时，去掉一层空格。
                    if content.count >= 2,
                       content.hasPrefix(" "),
                       content.hasSuffix(" "),
                       !content.trimmingCharacters(in: .whitespaces).isEmpty {
                        content = String(content.dropFirst().dropLast())
                    }
                    segments.append(MarkdownSegment(id: id, kind: .inlineCode, content: content))
                    id += 1
                    cursor = close.upperBound
                    continue
                }
                buffer += String(text[cursor..<text.index(cursor, offsetBy: length)])
                cursor = text.index(cursor, offsetBy: length)
                continue
            }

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

    private static func fenceMarker(_ trimmed: String) -> String? {
        if trimmed.hasPrefix("```") { return "```" }
        if trimmed.hasPrefix("~~~") { return "~~~" }
        return nil
    }

    private static func headingContent(_ trimmed: String) -> (level: Int, content: String)? {
        var level = 0
        for character in trimmed {
            guard character == "#" else { break }
            level += 1
        }
        guard (1...6).contains(level) else { return nil }
        let rest = trimmed.dropFirst(level)
        guard rest.isEmpty || rest.first == " " || rest.first == "\t" else { return nil }
        // 行尾的装饰性 `###` 只在前面有空白时去掉，避免把 "C#" 这类内容吃掉。
        let content = rest
            .trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: #"\s+#+\s*$"#, with: "", options: .regularExpression)
        return (level, content.trimmingCharacters(in: .whitespaces))
    }

    /// 解析列表项；返回 nil 表示不是列表行。
    private static func listItem(from line: String) -> (marker: String, content: String, indent: Int)? {
        let leading = line.prefix { $0 == " " || $0 == "\t" }
        let columns = leading.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
        let indent = min(6, columns / 2)
        let rest = line.dropFirst(leading.count)

        if let first = rest.first, "-*+".contains(first) {
            let after = rest.dropFirst()
            guard after.isEmpty || after.first == " " || after.first == "\t" else { return nil }
            return ("•", after.trimmingCharacters(in: .whitespaces), indent)
        }

        var digits = 0
        for character in rest {
            guard character.isNumber, digits < 9 else { break }
            digits += 1
        }
        guard digits > 0 else { return nil }
        let afterDigits = rest.dropFirst(digits)
        guard let delimiter = afterDigits.first, delimiter == "." || delimiter == ")" else { return nil }
        let after = afterDigits.dropFirst()
        guard after.isEmpty || after.first == " " || after.first == "\t" else { return nil }
        let number = rest.prefix(digits)
        return ("\(number).", after.trimmingCharacters(in: .whitespaces), indent)
    }

    private static func isBlockStart(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if fenceMarker(trimmed) != nil { return true }
        if headingContent(trimmed) != nil { return true }
        if trimmed.hasPrefix(">") { return true }
        if listItem(from: line) != nil { return true }
        return false
    }

    private static func backtickRun(in text: String, at start: String.Index) -> Int {
        var cursor = start
        var count = 0
        while cursor < text.endIndex, text[cursor] == "`" {
            count += 1
            cursor = text.index(after: cursor)
        }
        return count
    }

    private static func findClosingBackticks(in text: String, from start: String.Index, length: Int) -> Range<String.Index>? {
        var cursor = start
        while cursor < text.endIndex {
            if text[cursor] == "`" {
                let run = backtickRun(in: text, at: cursor)
                if run == length {
                    return cursor..<text.index(cursor, offsetBy: length)
                }
                cursor = text.index(cursor, offsetBy: run)
                continue
            }
            cursor = text.index(after: cursor)
        }
        return nil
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

    /// 取纯文本正文（用于通知摘要、复制等场景）：去掉块级与行内标记。
    public static func plainText(_ raw: String) -> String {
        let lines = segments(from: raw).map { segment -> String in
            switch segment.kind {
            case .codeBlock, .math:
                return segment.content
            case .listItem:
                return "\(segment.marker ?? "•") \(String(attributedText(segment.content).characters))"
            default:
                return String(attributedText(segment.content).characters)
            }
        }
        return lines.joined(separator: "\n")
    }
}
