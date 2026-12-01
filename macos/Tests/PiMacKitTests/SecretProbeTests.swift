import XCTest
@testable import PiMacKit

/// 「测试连接」回执的解码口径。
///
/// 后端字段是 camelCase（`keyVerified` / `latencyMs`），这里钉住客户端解析，
/// 免得哪天服务端改名后界面静默变成「未知」。
final class SecretProbeTests: XCTestCase {
    private func decode(_ json: String) throws -> SecretProbeResult {
        try JSONDecoder().decode(SecretProbeResult.self, from: Data(json.utf8))
    }

    func testDecodesVerifiedResult() throws {
        let result = try decode(
            """
            {"name":"OPENAI_API_KEY","provider":"openai","outcome":"verified","ok":true,
             "status":200,"latencyMs":312,"keyVerified":true,
             "endpoint":"https://api.openai.com/v1/models",
             "message":"连接成功，密钥有效。","note":null,"source":"input"}
            """
        )
        XCTAssertEqual(result.outcome, "verified")
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.keyVerified, true)
        XCTAssertEqual(result.status, 200)
        XCTAssertEqual(result.latencyMs, 312)
        XCTAssertEqual(result.endpoint, "https://api.openai.com/v1/models")
        XCTAssertEqual(result.source, "input")
    }

    func testDecodesUnauthorizedResult() throws {
        let result = try decode(
            """
            {"name":"DEEPSEEK_API_KEY","provider":"deepseek","outcome":"unauthorized","ok":false,
             "status":401,"latencyMs":120,"keyVerified":false,
             "endpoint":"https://api.deepseek.com/models","message":"密钥被拒绝：HTTP 401。"}
            """
        )
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.keyVerified, false)
        XCTAssertEqual(result.status, 401)
    }

    func testRateLimitedCountsAsReachableButKeepsKeyVerified() throws {
        // 429 表示认证已过，只是此刻被限流：界面据此显示橙色「可用」而不是红色失败。
        let result = try decode(
            """
            {"name":"OPENAI_API_KEY","outcome":"rate_limited","ok":true,"status":429,
             "keyVerified":true,"message":"密钥有效，但当前被限流。"}
            """
        )
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.keyVerified, true)
        XCTAssertEqual(result.status, 429)
    }

    func testNoModelsApiIsNotAKeyFailure() throws {
        // 对方没有可探的 models 端点：测不出来，不能据此判定密钥无效。
        let result = try decode(
            """
            {"name":"MOONSHOT_API_KEY","outcome":"no_models_api","ok":false,"status":404,
             "keyVerified":false,"message":"对方没有可探活的接口，判定不了。"}
            """
        )
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.outcome, "no_models_api")
        XCTAssertEqual(result.keyVerified, false)
    }

    func testUnsupportedKeyStillDecodes() throws {
        let result = try decode(
            """
            {"name":"AZURE_OPENAI_API_KEY","outcome":"unsupported","ok":false,
             "keyVerified":false,"message":"该键不支持探活。"}
            """
        )
        XCTAssertEqual(result.outcome, "unsupported")
        XCTAssertNil(result.status)
        XCTAssertNil(result.endpoint)
    }

    func testMissingOptionalFieldsDoNotBreakDecoding() throws {
        let result = try decode(#"{"ok":false}"#)
        XCTAssertNil(result.outcome)
        XCTAssertNil(result.message)
        XCTAssertFalse(result.succeeded)
    }
}
