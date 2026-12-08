import JavaScriptCore
import XCTest
@testable import KouenApp

@MainActor
final class JSStringLiteralTests: XCTestCase {
    func test_TC1204_FEUT_carriageReturnAndQuotesRoundTrip() {
        let input = "a\r\nb\t\"q\" \\ 'x' \u{2028}"
        let ctx = JSContext()!
        let result = ctx.evaluateScript("(\(DaemonSyncService.jsStringLiteral(input)))")
        XCTAssertEqual(result?.toString(), input)
    }

    func test_interactScriptEncodesHostileElementIDWithoutInjection() throws {
        let hostileID = "x']; __pwned = true; ('"
        let script = try XCTUnwrap(DaemonSyncService.interactScript(action: "click", elementID: hostileID, text: nil))
        let ctx = JSContext()!
        ctx.evaluateScript("""
        var __pwned = false;
        var __clicked = false;
        var __expectedID = \(DaemonSyncService.jsStringLiteral(hostileID));
        var document = {
          querySelectorAll: function() {
            return [{
              getAttribute: function(name) { return name === 'data-kouen-ref' ? __expectedID : null; },
              click: function() { __clicked = true; }
            }];
          }
        };
        """)
        let result = ctx.evaluateScript(script)
        XCTAssertNil(ctx.exception, "interactScript must not produce a JS syntax/runtime error for hostile elementID")
        XCTAssertEqual(ctx.objectForKeyedSubscript("__pwned")?.toBool(), false)
        XCTAssertEqual(ctx.objectForKeyedSubscript("__clicked")?.toBool(), true)
        XCTAssertEqual(result?.toString(), #"{"ok":true}"#)
    }
}
