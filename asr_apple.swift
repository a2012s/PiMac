import AppKit
import CoreMedia
import Foundation
import Speech
import SwiftUI
import Translation

// 字幕工坊 Apple 系统离线后端（macOS 26+）
// 能力来自 Apple 原生 SpeechAnalyzer/SpeechTranscriber 与 TranslationSession，
// 全程在设备端完成，不上传音频或字幕文本。
//
// 子命令：
//   check [--lang ja|ko|auto] [--target zh-Hans|zh-Hant]  输出 JSON 环境状态
//   install [--lang ja|ko|auto] [--target zh-Hans|zh-Hant] 安装语音与翻译语言包
//   asr <audio.wav> <out.srt> <lang>                       语音识别并输出原语言 SRT
//   translate <in.srt> <out.srt> [--source ja|ko] [--target zh-Hans]
//   test [--source ja] [--target zh-Hans]                  翻译后端连接测试（JSON）

// MARK: - Utilities

private struct TimeoutError: Error, CustomStringConvertible {
    let what: String
    var description: String { "\(what) 超时" }
}

private struct BackendError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

private func withDeadline<T>(_ seconds: Double, _ what: String, _ work: @escaping () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await work() }
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            throw TimeoutError(what: what)
        }
        let value = try await group.next()!
        group.cancelAll()
        return value
    }
}

private func localeTag(_ lang: String) -> String {
    switch lang.lowercased() {
    case "ja", "jp", "ja_jp", "ja-jp": return "ja_JP"
    case "ko", "kr", "ko_kr", "ko-kr": return "ko_KR"
    case "zh", "zh_cn", "zh-cn", "zh_hans", "zh-hans": return "zh_CN"
    default: return "ja_JP"
    }
}

private func languageCode(_ lang: String) -> String {
    switch lang.lowercased() {
    case "ja", "jp", "ja_jp", "ja-jp": return "ja"
    case "ko", "kr", "ko_kr", "ko-kr": return "ko"
    case "zh", "zh_cn", "zh-cn", "zh_hans", "zh-hans": return "zh"
    default: return "ja"
    }
}

private func argValue(_ flag: String, default defaultValue: String) -> String {
    guard let i = CommandLine.arguments.firstIndex(of: flag), i + 1 < CommandLine.arguments.count else {
        return defaultValue
    }
    return CommandLine.arguments[i + 1]
}

private func srtTime(_ seconds: Double) -> String {
    let s = max(0, seconds)
    let h = Int(s / 3600)
    let m = Int((s - Double(h) * 3600) / 60)
    let sec = Int(s - Double(h) * 3600 - Double(m) * 60)
    let ms = Int((s - floor(s)) * 1000 + 0.5)
    let normMs = min(999, max(0, ms))
    return String(format: "%02d:%02d:%02d,%03d", h, m, sec, normMs)
}

private func parseSRTTime(_ text: String) -> Double? {
    let parts = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".").split(separator: ":")
    guard parts.count == 3,
          let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]) else { return nil }
    return h * 3600 + m * 60 + s
}

private struct Cue {
    var index: Int
    var start: Double
    var end: Double
    var text: String
}

private func parseSRT(_ path: String) throws -> [Cue] {
    let raw = try String(contentsOfFile: path, encoding: .utf8)
    let blocks = raw.replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
        .components(separatedBy: "\n\n")
    var cues: [Cue] = []
    for block in blocks {
        let lines = block.split(separator: "\n", omittingEmptySubsequences: false).map { String($0) }
        guard lines.count >= 3 else { continue }
        let idx = Int(lines[0].trimmingCharacters(in: .whitespaces)) ?? (cues.count + 1)
        let times = lines[1].split(separator: "-->")
        guard times.count == 2,
              let st = parseSRTTime(String(times[0])),
              let en = parseSRTTime(String(times[1])) else { continue }
        let text = lines.dropFirst(2).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            cues.append(Cue(index: idx, start: st, end: en, text: text))
        }
    }
    return cues
}

private func writeSRT(_ cues: [Cue], to path: String) throws {
    var out = ""
    for (i, c) in cues.enumerated() {
        out += "\(i + 1)\n\(srtTime(c.start)) --> \(srtTime(c.end))\n\(c.text)\n\n"
    }
    try out.write(toFile: path, atomically: true, encoding: .utf8)
}

// 读取 ffmpeg 生成的 16kHz 单声道 16-bit PCM WAV；直接定位 data chunk，避免额外转码
private func readWavPCM16Mono16k(_ path: String) throws -> Data {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    guard data.count > 44 else { throw BackendError(message: "WAV 文件过小或为空") }
    let bytes = [UInt8](data)
    func fourCC(_ off: Int) -> String {
        guard off + 4 <= bytes.count else { return "" }
        return String(bytes: bytes[off..<(off + 4)], encoding: .ascii) ?? ""
    }
    func u16(_ off: Int) -> UInt16 {
        UInt16(bytes[off]) | (UInt16(bytes[off + 1]) << 8)
    }
    func u32(_ off: Int) -> UInt32 {
        UInt32(bytes[off]) | (UInt32(bytes[off + 1]) << 8) | (UInt32(bytes[off + 2]) << 16) | (UInt32(bytes[off + 3]) << 24)
    }
    guard fourCC(0) == "RIFF", fourCC(8) == "WAVE" else {
        throw BackendError(message: "不是有效的 WAV 文件")
    }
    var off = 12
    var pcmStart = -1
    var pcmLength = 0
    while off + 8 <= bytes.count {
        let id = fourCC(off)
        let size = Int(u32(off + 4))
        let body = off + 8
        if id == "fmt " {
            guard body + 16 <= bytes.count else { break }
            let format = u16(body)
            let channels = u16(body + 2)
            let rate = u32(body + 4)
            let bits = u16(body + 14)
            guard format == 1, channels == 1, rate == 16000, bits == 16 else {
                throw BackendError(message: "需要 16kHz 单声道 16-bit PCM WAV，实际为 \(rate)Hz / \(channels)ch / \(bits)bit / fmt \(format)")
            }
        } else if id == "data" {
            pcmStart = body
            pcmLength = min(size, bytes.count - body)
            break
        }
        off = body + size + (size % 2)
    }
    guard pcmStart >= 0, pcmLength > 0 else { throw BackendError(message: "WAV 中没有 PCM 数据") }
    return data.subdata(in: pcmStart..<(pcmStart + pcmLength))
}

// MARK: - Speech assets / lease

@available(macOS 26.0, *)
private func makeTranscriber(_ locale: Locale) -> SpeechTranscriber {
    let attrs: Set<SpeechTranscriber.ResultAttributeOption> = [.audioTimeRange, .transcriptionConfidence]
    return SpeechTranscriber(locale: locale,
                             transcriptionOptions: [],
                             reportingOptions: [],
                             attributeOptions: attrs)
}

@available(macOS 26.0, *)
private func releaseAllSpeechLeases() async {
    let reserved = await AssetInventory.reservedLocales
    for loc in reserved {
        await AssetInventory.release(reservedLocale: loc)
    }
}

@available(macOS 26.0, *)
private func ensureSpeechAsset(_ locale: Locale, install: Bool, progress: @escaping (Double) -> Void) async throws -> Bool {
    // 以 SpeechTranscriber.installedLocales 为安装依据；AssetInventory.status 仅用于判断是否可下载
    let installedNow = await SpeechTranscriber.installedLocales
    if installedNow.contains(locale) { return true }
    let t = makeTranscriber(locale)
    let status = try await withDeadline(60, "查询语音模型状态") { await AssetInventory.status(forModules: [t]) }
    guard status == .supported else {
        throw BackendError(message: "Apple 语音模型不支持 \(locale.identifier)（status=\(status)）")
    }
    guard install else { return false }
    let request = try await withDeadline(60, "创建模型下载请求") {
        try await AssetInventory.assetInstallationRequest(supporting: [t])
    }
    if let req = request {
        progress(0)
        try await withDeadline(3600, "语音模型下载") {
            try await req.downloadAndInstall()
        }
        progress(1)
    }
    return await SpeechTranscriber.installedLocales.contains(locale)
}

// MARK: - Translation session

@available(macOS 26.0, *)
private func makeTranslationSession(source: Locale.Language, target: Locale.Language) -> TranslationSession {
    if #available(macOS 26.4, *) {
        return TranslationSession(installedSource: source, target: target, preferredStrategy: .highFidelity)
    }
    return TranslationSession(installedSource: source, target: target)
}

@available(macOS 26.0, *)
private func checkTranslationStatus(source: Locale.Language, target: Locale.Language) async throws -> LanguageAvailability.Status {
    try await withDeadline(30, "查询翻译语言状态") { await LanguageAvailability().status(from: source, to: target) }
}

@available(macOS 26.0, *)
private func prepareTranslationSession(_ session: TranslationSession) async throws {
    try await withDeadline(120, "准备翻译会话") {
        try await session.prepareTranslation()
    }
}

@available(macOS 26.0, *)
private func translateBatch(_ texts: [String], session: TranslationSession, normalize: StringTransform?) async throws -> [String] {
    let requests = texts.enumerated().map { i, text in
        TranslationSession.Request(sourceText: text, clientIdentifier: "\(i)")
    }
    let responses: [TranslationSession.Response] = try await withDeadline(180, "批量翻译") {
        try await session.translations(from: requests)
    }
    var byID: [String: String] = [:]
    for r in responses {
        guard let id = r.clientIdentifier else { continue }
        var text = r.targetText
        if let normalize { text = text.applyingTransform(normalize, reverse: false) ?? text }
        byID[id] = text
    }
    var out: [String] = []
    out.reserveCapacity(texts.count)
    for i in texts.indices {
        guard let text = byID["\(i)"] else { break }
        out.append(text)
    }
    guard out.count == texts.count else {
        throw BackendError(message: "翻译服务只返回 \(out.count)/\(texts.count) 条结果")
    }
    // 检测静默回显：整批原文几乎原样返回，视为服务未真正翻译
    let echoed = zip(texts, out).filter { $0.0 == $0.1 }.count
    if texts.count >= 3 && echoed == texts.count {
        throw BackendError(message: "翻译服务返回原文回显，未执行翻译")
    }
    return out
}

@available(macOS 26.0, *)
private func normalizeTransform(for target: Locale.Language) -> StringTransform? {
    let t = target.minimalIdentifier.lowercased()
    if t == "zh" || t.hasPrefix("zh-hans") || t == "zh-cn" { return StringTransform("Hant-Hans") }
    if t.hasPrefix("zh-hant") || t == "zh-tw" || t == "zh-hk" { return StringTransform("Hans-Hant") }
    return nil
}

// MARK: - Command: check

@available(macOS 26.0, *)
private func runCheck(lang: String, targetID: String) async throws {
    let speechAvailable = SpeechTranscriber.isAvailable
    let supported = await SpeechTranscriber.supportedLocales.map(\.identifier).sorted()
    let installed = await SpeechTranscriber.installedLocales.map(\.identifier).sorted()
    let wanted = lang == "auto" ? ["ja_JP", "ko_KR"] : [localeTag(lang)]
    var speechStatus: [String: String] = [:]
    var speechNeeded: [String] = []
    for tag in wanted {
        let loc = Locale(identifier: tag)
        let t = makeTranscriber(loc)
        let st = await AssetInventory.status(forModules: [t])
        speechStatus[tag] = "\(st)"
        if !installed.contains(tag) { speechNeeded.append(tag) }
    }
    await releaseAllSpeechLeases()

    let src = Locale.Language(identifier: languageCode(lang == "auto" ? "ja" : lang))
    let dst = Locale.Language(identifier: targetID)
    let trStatus = try await checkTranslationStatus(source: src, target: dst)
    let trInstalled = (trStatus == .installed)
    let trSupported = await LanguageAvailability().supportedLanguages.map(\.minimalIdentifier).sorted()
    let highFidelity: Bool = { if #available(macOS 26.4, *) { return true } else { return false } }()

    let obj: [String: Any] = [
        "macOS": ProcessInfo.processInfo.operatingSystemVersionString,
        "speechAvailable": speechAvailable,
        "speechSupported": supported,
        "speechInstalled": installed,
        "speechNeeded": speechNeeded,
        "speechStatus": speechStatus,
        "translationSupported": trSupported,
        "translationStatus": "\(trStatus)",
        "translationInstalled": trInstalled,
        "highFidelity": highFidelity,
        "ready": speechAvailable && speechNeeded.isEmpty && trInstalled
    ]
    if let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
       let str = String(data: data, encoding: .utf8) {
        print(str)
    }
}

// MARK: - Command: install

@available(macOS 26.0, *)
private struct InstallHostView: View {
    let source: Locale.Language
    let target: Locale.Language
    @State private var config: TranslationSession.Configuration?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("下载 Apple 翻译语言包").font(.headline)
            Text("若系统弹出确认窗口，请点「下载」；完成后本窗口自动关闭。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(width: 380, height: 110)
        .onAppear {
            config = TranslationSession.Configuration(source: source, target: target)
        }
        .translationTask(config) { session in
            print("正在请求系统下载翻译语言包…")
            do {
                try await session.prepareTranslation()
                print("翻译语言包已就绪")
            } catch {
                logErr("翻译语言包下载失败：\(error)")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
        }
    }
}

@available(macOS 26.0, *)
private func showTranslationDownloadWindow(source: Locale.Language, target: Locale.Language) {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 380, height: 110),
        styleMask: [.titled, .closable], backing: .buffered, defer: false
    )
    window.title = "字幕工坊 · Apple 语言包"
    window.contentView = NSHostingView(rootView: InstallHostView(source: source, target: target))
    window.center()
    window.makeKeyAndOrderFront(nil)
    app.activate(ignoringOtherApps: true)
    Timer.scheduledTimer(withTimeInterval: 180, repeats: false) { _ in
        logErr("翻译语言包下载等待超时；可在「系统设置 → 通用 → 语言与地区 → 翻译语言」手动下载")
        app.terminate(nil)
    }
}

@available(macOS 26.0, *)
private final class InstallAppDelegate: NSObject, NSApplicationDelegate {
    let lang: String
    let targetID: String
    init(lang: String, targetID: String) {
        self.lang = lang
        self.targetID = targetID
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            await performInstall(lang: lang, targetID: targetID)
        }
    }
}

@available(macOS 26.0, *)
private func performInstall(lang: String, targetID: String) async {
    let src = Locale.Language(identifier: languageCode(lang == "auto" ? "ja" : lang))
    let dst = Locale.Language(identifier: targetID)
    let tags = lang == "auto" ? ["ja_JP", "ko_KR"] : [localeTag(lang)]
    var speechErrors: [String] = []
    // 系统资产下载服务依赖主 runloop，因此整个下载必须在 NSApplication.run() 期间执行
    for tag in tags {
        let loc = Locale(identifier: tag)
        do {
            _ = try await ensureSpeechAsset(loc, install: true) { p in
                print("语音模型 \(tag) 下载 \(Int(p * 100))%")
            }
            print("语音模型 \(tag): 已安装")
        } catch {
            speechErrors.append("\(tag): \(error)")
            logErr("语音模型 \(tag) 下载失败: \(error)")
        }
    }
    await releaseAllSpeechLeases()

    let status = (try? await checkTranslationStatus(source: src, target: dst)) ?? .unsupported
    if status == .installed {
        print("翻译语言包 \(src.minimalIdentifier)→\(dst.minimalIdentifier): 已安装")
        if !speechErrors.isEmpty { logErr("部分语音包未就绪：\(speechErrors.joined(separator: "; "))") }
        await MainActor.run { NSApp.terminate(nil) }
        return
    }
    guard status == .supported else {
        logErr("翻译语言包不支持 \(src.minimalIdentifier)→\(dst.minimalIdentifier)（status=\(status)）")
        await MainActor.run { NSApp.terminate(nil) }
        return
    }
    await MainActor.run { showTranslationDownloadWindow(source: src, target: dst) }
}

@available(macOS 26.0, *)
private var installAppDelegate: InstallAppDelegate?

@available(macOS 26.0, *)
private func runInstall(lang: String, targetID: String) {
    let app = NSApplication.shared
    let delegate = InstallAppDelegate(lang: lang, targetID: targetID)
    installAppDelegate = delegate
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}

private func logErr(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

// MARK: - Command: asr

@available(macOS 26.0, *)
private struct Word {
    var start: Double
    var end: Double
    var text: String
    var confidence: Double
}

@available(macOS 26.0, *)
private func transcribeWindow(pcm: Data, startSeconds: Double, locale: Locale, analyzerFormat: AVAudioFormat) async throws -> [Word] {
    let inputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    let t = makeTranscriber(locale)
    let analyzer = SpeechAnalyzer(modules: [t])
    let collector = Task {
        (try await t.results.reduce(into: [Word]()) { acc, r in
            guard r.isFinal else { return }
            for run in r.text.runs {
                let text = String(r.text[run.range].characters)
                guard let tr = run.audioTimeRange else {
                    if !acc.isEmpty, !text.trimmingCharacters(in: .whitespaces).isEmpty {
                        acc[acc.count - 1].text += text
                    }
                    continue
                }
                let ws = startSeconds + CMTimeGetSeconds(tr.start)
                let we = startSeconds + CMTimeGetSeconds(tr.end)
                guard ws.isFinite, we.isFinite, ws >= 0, we > ws else {
                    if !acc.isEmpty, !text.trimmingCharacters(in: .whitespaces).isEmpty {
                        acc[acc.count - 1].text += text
                    }
                    continue
                }
                acc.append(Word(start: ws, end: we, text: text, confidence: run.transcriptionConfidence ?? -1))
            }
        })
    }

    let direct = analyzerFormat.commonFormat == .pcmFormatInt16 &&
        analyzerFormat.sampleRate == 16000 &&
        analyzerFormat.channelCount == 1 && analyzerFormat.isInterleaved
    let converter = direct ? nil : AVAudioConverter(from: inputFormat, to: analyzerFormat)
    converter?.primeMethod = .none

    let (stream, cont) = AsyncStream.makeStream(of: AnalyzerInput.self)
    let totalFrames = pcm.count / 2
    let chunk = 16000
    do {
        var off = 0
        try pcm.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Int16.self)
            while off < totalFrames {
                let n = min(chunk, totalFrames - off)
                guard let inBuf = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(n)) else {
                    throw BackendError(message: "无法创建音频缓冲")
                }
                inBuf.frameLength = AVAudioFrameCount(n)
                memcpy(inBuf.int16ChannelData![0], src.baseAddress! + off, n * 2)
                let ts = CMTime(value: Int64(off), timescale: 16000)
                if let converter {
                    let cap = AVAudioFrameCount(Double(n) * analyzerFormat.sampleRate / 16000 + 64)
                    guard let outBuf = AVAudioPCMBuffer(pcmFormat: analyzerFormat, frameCapacity: cap) else {
                        throw BackendError(message: "无法创建转换缓冲")
                    }
                    var consumed = false
                    var err: NSError?
                    converter.convert(to: outBuf, error: &err) { _, status in
                        if consumed { status.pointee = .noDataNow; return nil }
                        consumed = true
                        status.pointee = .haveData
                        return inBuf
                    }
                    if let err { throw err }
                    if outBuf.frameLength > 0 {
                        let outSample = Int64((Double(off) / 16000.0) * analyzerFormat.sampleRate)
                        let tsOut = CMTime(value: outSample, timescale: CMTimeScale(analyzerFormat.sampleRate))
                        cont.yield(AnalyzerInput(buffer: outBuf, bufferStartTime: tsOut))
                    }
                } else {
                    cont.yield(AnalyzerInput(buffer: inBuf, bufferStartTime: ts))
                }
                off += n
            }
        }
        cont.finish()
        try await analyzer.start(inputSequence: stream)
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        let words = try await collector.value
        return words
    } catch {
        cont.finish()
        collector.cancel()
        await analyzer.cancelAndFinishNow()
        throw error
    }
}

@available(macOS 26.0, *)
private func groupWordsIntoCues(_ words: [Word], maxGap: Double = 0.45, maxDuration: Double = 8.0, maxChars: Int = 48) -> [Cue] {
    let valid = words.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.end > $0.start }
    guard !valid.isEmpty else { return [] }
    var cues: [Cue] = []
    var cur: [Word] = [valid[0]]
    func flush() {
        guard !cur.isEmpty else { return }
        let text = cur.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            cues.append(Cue(index: cues.count + 1,
                            start: cur.first!.start,
                            end: cur.last!.end,
                            text: text))
        }
        cur.removeAll()
    }
    let sentenceEnd = CharacterSet(charactersIn: "。！？!?…")
    let comma = CharacterSet(charactersIn: "、,，")
    for i in 1..<valid.count {
        let w = valid[i]
        let prev = cur.last!
        let gap = w.start - prev.end
        let duration = w.end - cur.first!.start
        let chars = cur.reduce(0) { $0 + $1.text.count }
        let prevText = prev.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let endsSentence = prevText.unicodeScalars.contains { sentenceEnd.contains($0) }
        let endsComma = prevText.unicodeScalars.contains { comma.contains($0) }
        let shouldSplit = gap > maxGap || duration > maxDuration ||
            chars + w.text.count > maxChars ||
            (endsSentence && chars >= 8) ||
            (endsComma && chars >= 26)
        if shouldSplit {
            flush()
        }
        cur.append(w)
    }
    flush()
    // 合并过短的碎片（<0.25s）到相邻字幕
    var merged: [Cue] = []
    for c in cues {
        if let last = merged.last,
           (c.end - c.start) < 0.25 || (last.end - last.start) < 0.25,
           c.start - last.end < 0.8 {
            merged[merged.count - 1].end = max(last.end, c.end)
            merged[merged.count - 1].text += c.text
        } else {
            merged.append(c)
        }
    }
    for i in merged.indices { merged[i].index = i + 1 }
    return merged
}

@available(macOS 26.0, *)
private func runASR(wavPath: String, srtPath: String, lang: String) async throws {
    let locale = Locale(identifier: localeTag(lang))
    let pcm = try readWavPCM16Mono16k(wavPath)
    let totalSeconds = Double(pcm.count / 2) / 16000
    print("Apple 端侧识别：\(locale.identifier)，音频 \(String(format: "%.1f", totalSeconds)) 秒")

    let installed = try await ensureSpeechAsset(locale, install: false) { _ in }
    guard installed else {
        throw BackendError(message: "缺少 Apple 语音模型 \(locale.identifier)，请先运行：asr_apple install --lang \(languageCode(lang))")
    }
    do {
        _ = try await withDeadline(60, "预留语音模型") {
            try await AssetInventory.reserve(locale: locale)
        }
    } catch {
        throw BackendError(message: "无法预留语音模型 \(locale.identifier)：\(error)")
    }
    defer { Task { await releaseAllSpeechLeases() } }

    let fmt = try await withDeadline(60, "查询音频格式") {
        await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [makeTranscriber(locale)])
    }
    guard let fmt else {
        throw BackendError(message: "系统语音模型无法处理 16kHz 音频")
    }

    let window = 60.0
    let overlap = 1.5
    let padFrames = Int(1.5 * 16000)
    var coverUntil = 0.0
    var allWords: [Word] = []
    var position = 0.0
    var attempt = 0

    while position < totalSeconds {
        let winStart = position
        let winEnd = min(totalSeconds, position + window)
        let s0 = Int(winStart * 16000)
        let s1 = min(pcm.count / 2, Int(winEnd * 16000))
        var windowPCM = pcm.subdata(in: (s0 * 2)..<(s1 * 2))
        windowPCM.append(Data(count: padFrames * 2))
        let audioSeconds = Double(windowPCM.count / 2) / 16000
        let limit = 120 + 2 * audioSeconds

        var words: [Word] = []
        var retried = false
        while true {
            do {
                words = try await withDeadline(limit, "语音识别窗口") {
                    try await transcribeWindow(pcm: windowPCM, startSeconds: winStart, locale: locale, analyzerFormat: fmt)
                }
                break
            } catch {
                if retried { throw error }
                retried = true
                print("识别窗口重试：\(error)")
            }
        }
        for w in words {
            guard w.end > coverUntil, w.start < winEnd else { continue }
            coverUntil = max(coverUntil, w.end)
            allWords.append(w)
        }
        let pct = Int(min(100, (winEnd / max(0.01, totalSeconds)) * 100))
        print("识别进度 \(pct)%（\(srtTime(winEnd)) / \(srtTime(totalSeconds))）")
        attempt += 1
        if winEnd >= totalSeconds { break }
        position = winEnd - overlap
        if attempt > 500 { break }
    }

    let cues = groupWordsIntoCues(allWords)
    try writeSRT(cues, to: srtPath)
    for c in cues {
        print("[\(srtTime(c.start)) --> \(srtTime(c.end))] \(c.text)")
    }
    print("识别完成，共 \(cues.count) 条字幕")
}

// MARK: - Command: translate / test

@available(macOS 26.0, *)
private func runTranslate(inSRT: String, outSRT: String, sourceID: String, targetID: String) async throws {
    let cues = try parseSRT(inSRT)
    guard !cues.isEmpty else { throw BackendError(message: "输入 SRT 为空") }
    let src = Locale.Language(identifier: languageCode(sourceID))
    let dst = Locale.Language(identifier: targetID)
    let status = try await checkTranslationStatus(source: src, target: dst)
    guard status == .installed else {
        throw BackendError(message: "Apple 翻译语言包 \(src.minimalIdentifier)→\(dst.minimalIdentifier) 未安装（status=\(status)），请先运行：asr_apple install --lang \(src.minimalIdentifier)")
    }
    let session = makeTranslationSession(source: src, target: dst)
    try await prepareTranslationSession(session)
    let norm = normalizeTransform(for: dst)

    var translated: [String] = []
    let batchSize = 50
    var i = 0
    while i < cues.count {
        let end = min(cues.count, i + batchSize)
        let batch = Array(cues[i..<end])
        var out: [String]? = nil
        for attempt in 0..<2 {
            do {
                out = try await translateBatch(batch.map(\.text), session: session, normalize: norm)
                break
            } catch {
                if attempt == 1 { throw error }
                session.cancel()
                print("翻译批次重试（\(i + 1)-\(end)）：\(error)")
                try await Task.sleep(for: .seconds(1))
            }
        }
        guard let out else { throw BackendError(message: "翻译批次失败") }
        print("译文 \(i + 1)-\(end)/\(cues.count)")
        for (j, c) in batch.enumerated() {
            print("#\(c.index) 原文：\(c.text)")
            print("#\(c.index) 中文：\(out[j])")
        }
        translated.append(contentsOf: out)
        // 逐批落盘，中途失败也保留已完成部分
        var result = cues
        for k in i..<end { result[k].text = translated[k] }
        try writeSRT(result, to: outSRT)
        i = end
    }
    print("翻译完成 → \(outSRT)")
}

@available(macOS 26.0, *)
private func runTest(sourceID: String, targetID: String) async {
    let src = Locale.Language(identifier: languageCode(sourceID))
    let dst = Locale.Language(identifier: targetID)
    var obj: [String: Any] = [
        "ok": false,
        "detail": "检查语言包状态失败"
    ]
    do {
        let status = try await checkTranslationStatus(source: src, target: dst)
        obj["detail"] = "语言包状态：\(status)"
        guard status == .installed else {
            throw BackendError(message: "语言包 \(src.minimalIdentifier)→\(dst.minimalIdentifier) 未安装（status=\(status)），请先运行 asr_apple install")
        }
        let session = makeTranslationSession(source: src, target: dst)
        try await prepareTranslationSession(session)
        let out = try await translateBatch(["おはようございます、今日はいい天気ですね。"], session: session, normalize: normalizeTransform(for: dst))
        obj = ["ok": true, "detail": "Apple 端侧翻译就绪（\(src.minimalIdentifier)→\(dst.minimalIdentifier)）：\(out.first ?? "")"]
    } catch {
        obj["detail"] = "\(obj["detail"] as? String ?? "")；\(error)"
    }
    if let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
       let str = String(data: data, encoding: .utf8) {
        print(str)
    }
}

// MARK: - Entry

@main
struct AppleCaptionBackend {
    static func main() async {
        let args = CommandLine.arguments
        let cmd = args.count > 1 ? args[1] : "check"
        guard #available(macOS 26.0, *) else {
            fputs("Apple 系统离线后端需要 macOS 26 及以上。\n", stderr)
            exit(2)
        }
        do {
            switch cmd {
            case "check":
                try await runCheck(lang: argValue("--lang", default: "ja"),
                                   targetID: argValue("--target", default: "zh-Hans"))
            case "install":
                runInstall(lang: argValue("--lang", default: "ja"),
                           targetID: argValue("--target", default: "zh-Hans"))
            case "asr":
                guard args.count >= 4 else { throw BackendError(message: "用法：asr <audio.wav> <out.srt> <lang>") }
                try await runASR(wavPath: args[2], srtPath: args[3], lang: args.count > 4 ? args[4] : "ja")
            case "translate":
                guard args.count >= 4 else { throw BackendError(message: "用法：translate <in.srt> <out.srt> [--source ja] [--target zh-Hans]") }
                try await runTranslate(inSRT: args[2], outSRT: args[3],
                                       sourceID: argValue("--source", default: "ja"),
                                       targetID: argValue("--target", default: "zh-Hans"))
            case "test":
                await runTest(sourceID: argValue("--source", default: "ja"),
                              targetID: argValue("--target", default: "zh-Hans"))
            default:
                throw BackendError(message: "未知子命令：\(cmd)")
            }
        } catch {
            fputs("Apple 后端错误：\(error)\n", stderr)
            exit(1)
        }
    }
}
