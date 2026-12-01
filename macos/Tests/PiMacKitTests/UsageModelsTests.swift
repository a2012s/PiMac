import XCTest
@testable import PiMacKit

/// usage 帧的解码与展示口径。
///
/// 这两帧的数据来自 pi 的 `message.usage`（与它自己 TUI footer 同源），字段一旦
/// 对不上就会静默显示成空 —— 用真实抓到的报文钉住。
final class UsageModelsTests: XCTestCase {
    private let decoder = JSONDecoder()

    func testDecodeMessageUsageReport() throws {
        let json = """
        {"type":"usage.message","projectId":"p1","turnId":"t1","messageId":"t1-assistant",
         "model":"qwen3.8-flash","provider":"bailian","stopReason":"stop",
         "usage":{"input":618,"output":16,"cacheRead":8192,"cacheWrite":0,"totalTokens":8826,
                  "cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},
         "contextWindow":131072}
        """
        let report = try decoder.decode(MessageUsageReport.self, from: Data(json.utf8))
        XCTAssertEqual(report.messageId, "t1-assistant")
        XCTAssertEqual(report.model, "qwen3.8-flash")
        XCTAssertEqual(report.usage.input, 618)
        XCTAssertEqual(report.usage.cacheRead, 8192)
        XCTAssertEqual(report.usage.totalTokens, 8826)
        XCTAssertEqual(report.contextWindow, 131_072)
    }

    func testDecodeSessionUsageReport() throws {
        let json = """
        {"type":"usage.session","projectId":"p1","sessionId":"s1","model":"qwen3.8-flash",
         "contextWindow":131072,"contextTokens":8810,"contextPercent":6.7,
         "usage":{"input":618,"output":16,"cacheRead":8192,"cacheWrite":0,
                  "totalTokens":8826,"cost":0.0,"requests":1}}
        """
        let report = try decoder.decode(SessionUsageReport.self, from: Data(json.utf8))
        XCTAssertEqual(report.contextTokens, 8_810)
        XCTAssertEqual(report.contextPercent, 6.7, accuracy: 0.001)
        XCTAssertEqual(report.usage.requests, 1)
        XCTAssertEqual(report.usage.cacheRead, 8_192)
    }

    func testTokenFormatMatchesPiFooter() {
        // 与 pi footer 的 formatTokens 同口径：<1k 原样、<10k 一位小数、<1M 取整 k
        XCTAssertEqual(TokenFormat.short(0), "0")
        XCTAssertEqual(TokenFormat.short(618), "618")
        XCTAssertEqual(TokenFormat.short(8_826), "8.8k")
        XCTAssertEqual(TokenFormat.short(131_072), "131k")
        XCTAssertEqual(TokenFormat.short(1_500_000), "1.5M")
    }

    func testContextString() {
        XCTAssertEqual(
            TokenFormat.context(tokens: 8_810, window: 131_072, percent: 6.7),
            "8.8k/131k（6.7%）"
        )
        // 窗口未知时只报 token 数，不编一个百分比
        XCTAssertEqual(TokenFormat.context(tokens: 512, window: 0, percent: 0), "512")
    }
}
