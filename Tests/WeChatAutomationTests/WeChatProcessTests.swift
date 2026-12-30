import XCTest
@testable import WeChatAutomation

final class WeChatProcessTests: XCTestCase {
    private func hit(_ pattern: String, _ command: String) -> Bool { command.range(of: pattern, options: .regularExpression) != nil }

    func testTellsWeChatFromWeCom() {
        let wechat = "/Applications/WeChat.app/Contents/MacOS/WeChat"
        let page = "/Applications/WeChat.app/Contents/MacOS/WeChatAppEx.app/Contents/MacOS/WeChatAppEx --type=renderer"
        let oldPage = "/Users/a/Library/Containers/com.tencent.xinWeChat/Data/x/WeChatAppEx.app/Contents/MacOS/WeChatAppEx"
        let weComPage = "/Applications/企业微信.app/Contents/Frameworks/WeChatAppEx.app/Contents/MacOS/WeChatAppEx --type=renderer"
        XCTAssertTrue(hit(WeChatProcess.main, wechat))
        XCTAssertFalse(hit(WeChatProcess.pages, wechat))
        for command in [page, oldPage] {
            XCTAssertTrue(hit(WeChatProcess.pages, command), command)
            XCTAssertFalse(hit(WeChatProcess.main, command), command)
        }
        for other in [weComPage, "/Applications/WeChat.app/Contents/PlugIns/WeChatMacShare.appex/Contents/MacOS/WeChatMacShare", "/Applications/微信聊天助手.app/Contents/MacOS/WeChatExportHelper"] {
            XCTAssertFalse(hit(WeChatProcess.main, other) || hit(WeChatProcess.pages, other), other)
        }
    }
}
