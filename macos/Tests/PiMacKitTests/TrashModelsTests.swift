import Foundation
import XCTest
@testable import PiMacKit

/// 会话回收站的解码与展示口径。
///
/// 钉住三件事：
/// 1. `GET /api/sessions-trash` 的 `items` / `stats` 字段能被正确解析；
/// 2. 超限提示在「服务端给 overLimit」和「旧服务端没给、由客户端按限额自行判定」两种情况下都成立；
/// 3. `collect` 的 dryRun 语义不会被界面读反（预览 vs 已完成）。
final class TrashModelsTests: XCTestCase {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    func testDecodesTrashPayload() throws {
        let payload = try decode(
            TrashPayload.self,
            """
            {"items":[
              {"path":"/Users/me/.pi/agent/sessions/_trash/abc.jsonl","size":2048,"updatedAt":1764700000.5},
              {"path":"/Users/me/.pi/agent/sessions/_trash/def.jsonl","size":1024,"updatedAt":1764800000}
             ],
             "stats":{"count":2,"bytes":3072,"oldestAt":1764700000.5,"newestAt":1764800000,
                      "overLimit":false,
                      "limits":{"maxBytes":536870912,"maxEntries":500,"maxAgeDays":30}}}
            """
        )

        let items = try XCTUnwrap(payload.items)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].name, "abc.jsonl")
        XCTAssertEqual(items[0].sizeLabel, ByteCountFormatter.string(fromByteCount: 2048, countStyle: .file))
        XCTAssertEqual(items[0].updatedDate, Date(timeIntervalSince1970: 1764700000.5))

        let stats = try XCTUnwrap(payload.stats)
        XCTAssertEqual(stats.countValue, 2)
        XCTAssertEqual(stats.bytesValue, 3072)
        XCTAssertFalse(stats.isOverLimit)
        XCTAssertTrue(stats.overLimitReasons.isEmpty)
        XCTAssertEqual(stats.limits?.maxEntriesLabel, "500 条")
        XCTAssertEqual(stats.limits?.maxAgeDaysLabel, "30 天")
    }

    func testOverLimitReasonsCoverBytesAndEntries() throws {
        let stats = try decode(
            TrashStats.self,
            """
            {"count":620,"bytes":629145600,"oldestAt":null,"newestAt":null,"overLimit":true,
             "limits":{"maxBytes":536870912,"maxEntries":500,"maxAgeDays":30}}
            """
        )
        XCTAssertTrue(stats.isOverLimit)
        let reasons = stats.overLimitReasons
        XCTAssertEqual(reasons.count, 2, "占用与条目都超限时两条原因都要给出")
        XCTAssertTrue(reasons[0].hasPrefix("占用"))
        XCTAssertTrue(reasons[1].contains("620"))
    }

    func testOverLimitFallsBackToLimitComparisonWhenFieldMissing() throws {
        // 旧服务端没有 overLimit 字段：客户端必须自己比限额，不能当成"未超限"。
        let overByEntries = try decode(
            TrashStats.self,
            """
            {"count":501,"bytes":1024,"limits":{"maxBytes":536870912,"maxEntries":500,"maxAgeDays":30}}
            """
        )
        XCTAssertTrue(overByEntries.isOverLimit)

        let overByBytes = try decode(
            TrashStats.self,
            """
            {"count":1,"bytes":536870913,"limits":{"maxBytes":536870912,"maxEntries":500,"maxAgeDays":30}}
            """
        )
        XCTAssertTrue(overByBytes.isOverLimit)

        let withinLimits = try decode(TrashStats.self, """
        {"count":10,"bytes":1024,"limits":{"maxBytes":536870912,"maxEntries":500,"maxAgeDays":30}}
        """)
        XCTAssertFalse(withinLimits.isOverLimit)
    }

    func testDecodesDryRunCollectResult() throws {
        let result = try decode(
            TrashCollectResult.self,
            """
            {"dryRun":true,"scannedCount":3,"scannedBytes":4096,
             "removed":[{"path":"/t/_trash/a.jsonl","size":2048,"updatedAt":1764700000},
                        {"path":"/t/_trash/b.jsonl","size":1024,"updatedAt":1764800000}],
             "removedCount":2,"freedBytes":3072,"keptCount":1,"keptBytes":1024,
             "limits":{"maxBytes":536870912,"maxEntries":500,"maxAgeDays":30},
             "stats":{"count":3,"bytes":4096,"overLimit":false}}
            """
        )
        XCTAssertTrue(result.isPreview)
        XCTAssertTrue(result.hasCandidates)
        XCTAssertEqual(result.removedCountValue, 2)
        XCTAssertEqual(result.keptCountValue, 1)
        XCTAssertEqual(result.title, "清理预览（未删除任何文件）")
        XCTAssertTrue(result.summaryText.hasPrefix("将删除 2 条"))
    }

    func testDecodesRealCollectResult() throws {
        let result = try decode(
            TrashCollectResult.self,
            """
            {"dryRun":false,"scannedCount":2,"scannedBytes":3072,"removed":[],
             "removedCount":0,"freedBytes":0,"keptCount":2,"keptBytes":3072,
             "limits":{"maxBytes":536870912,"maxEntries":500,"maxAgeDays":30},
             "stats":{"count":2,"bytes":3072,"overLimit":false}}
            """
        )
        XCTAssertFalse(result.isPreview)
        XCTAssertFalse(result.hasCandidates, "removedCount 为 0 时真删按钮必须保持禁用")
        XCTAssertEqual(result.title, "清理完成")
        XCTAssertTrue(result.summaryText.hasPrefix("已删除 0 条"))
    }

    func testDryRunMissingDefaultsToPreview() throws {
        // `dryRun` 缺字段时按预览处理：宁可多一次确认，也不把未知结果当成已删除。
        let result = try decode(TrashCollectResult.self, """
        {"removedCount":1,"freedBytes":0}
        """)
        XCTAssertTrue(result.isPreview)
    }
}
