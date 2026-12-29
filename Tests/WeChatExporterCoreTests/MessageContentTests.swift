import XCTest
@testable import WeChatExporterCore

/// Nothing a person could read in WeChat may get lost on the way.
final class MessageContentTests: XCTestCase {
    private func app(_ type: Int, _ inner: String, title: String = "") -> ParsedMessagePayload {
        MessageContentParser.parse(type: 49, rawContent: "<?xml version=\"1.0\"?>\n<msg><appmsg appid=\"\" sdkver=\"0\"><title>\(title)</title><des /><type>\(type)</type>\(inner)</appmsg></msg>")
    }

    func testLinksKeepAddressAndDescription() {
        let raw = "<msg><appmsg><title><![CDATA[样例文章]]></title><description>不是它</description><des>一段 &amp; 摘要</des><type>5</type><url>https://example.com/a?x=1&amp;y=2</url><sourcedisplayname>样例号</sourcedisplayname></appmsg></msg>"
        let p = MessageContentParser.parse(type: 49, rawContent: raw)
        XCTAssertEqual(p.link, LinkAttachment(title: "样例文章", description: "一段 & 摘要", url: "https://example.com/a?x=1&y=2", sourceName: "样例号"))
        XCTAssertEqual(app(3, "<url>https://example.com/song</url>", title: "一首歌").link?.url, "https://example.com/song")
        // An empty tag must not swallow what follows it.
        XCTAssertNil(app(5, "<url>https://example.com</url><x><des>别处</des></x>", title: "标题").link?.description)
    }

    func testForwardedChatsKeepEveryLine() {
        let items = """
        <recordinfo><title>聊天记录</title><datalist count="4"><dataitem datatype="1" dataid="1"><sourcename>小林</sourcename><datadesc>第一条 &amp;lt;重要&amp;gt;</datadesc></dataitem>\
        <dataitem datatype="5" dataid="2"><sourcename>小王</sourcename><datatitle>看房指南</datatitle><link>https://example.com/guide?a=1&amp;amp;b=2</link></dataitem>\
        <dataitem datatype="8" dataid="3"><sourcename>小王</sourcename><datatitle>合同.pdf</datatitle></dataitem><dataitem datatype="2" dataid="4"><sourcename>小林</sourcename></dataitem></datalist></recordinfo>
        """
        let expected = "[聊天记录] 群聊的聊天记录\n小林：第一条 <重要>\n小王：[链接] 看房指南 https://example.com/guide?a=1&b=2\n小王：[文件] 合同.pdf\n小林：[图片]"
        let plain = items.replacingOccurrences(of: "&amp;", with: "&")
        XCTAssertEqual(app(19, "<recorditem><![CDATA[\(plain)]]></recorditem>", title: "群聊的聊天记录").displayText, expected)
        let escaped = plain.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        XCTAssertEqual(app(19, "<recorditem>\(escaped)</recorditem>", title: "群聊的聊天记录").displayText, expected)
        XCTAssertEqual(MessageContentParser.parse(type: 49, rawContent: "<msg><appmsg><title>记录</title><des>小林: 你好</des><type>19</type></appmsg></msg>").displayText, "[聊天记录] 记录\n小林: 你好")
    }

    func testOtherKinds() {
        XCTAssertEqual(app(51, "<finderFeed><nickname>样例号主</nickname><desc>带看新房源</desc></finderFeed>", title: "当前版本不支持展示该内容").displayText, "[视频号] 样例号主：带看新房源")
        XCTAssertEqual(app(87, "<textannouncement>周五&#x0A;交房</textannouncement>", title: "群公告").displayText, "[群公告] 周五\n交房")
        XCTAssertEqual(app(2000, "<wcpayinfo><feedesc>￥12.00</feedesc><pay_memo>定金</pay_memo></wcpayinfo>", title: "微信转账").displayText, "[微信转账] ￥12.00 微信转账 定金")
        XCTAssertEqual(MessageContentParser.parse(type: 42, rawContent: "<msg nickname=\"小王\" alias=\"wang01\" />").displayText, "[名片] 小王（微信号 wang01）")
        XCTAssertEqual(MessageContentParser.parse(type: 3, rawContent: "<msg><img hdlength=\"99\" length=\"2048\" /></msg>").displayText, "[图片] (2.0 KB)")
        XCTAssertEqual(MessageContentParser.unescapeXML("&#128077;&#38;lt;"), "👍&lt;")
        XCTAssertFalse(app(57, "<refermsg><type>1</type><displayname>小林</displayname><content>原文</content></refermsg>").displayText.contains("<"))
    }

    func testSystemMessagesNameThePeople() {
        let raw = """
        <sysmsg type="sysmsgtemplate"><sysmsgtemplate><content_template type="tmpl_type_profile"><plain><![CDATA[]]></plain><template><![CDATA["$username$"邀请"$names$"加入了群聊]]></template><link_list>\
        <link name="username" type="link_profile"><memberlist><member><username>a</username><nickname><![CDATA[小林]]></nickname></member></memberlist></link>\
        <link name="names" type="link_profile"><memberlist><member><nickname><![CDATA[小王]]></nickname></member><member><nickname><![CDATA[小陈]]></nickname></member></memberlist><separator><![CDATA[、]]></separator></link></link_list></content_template></sysmsgtemplate></sysmsg>
        """
        XCTAssertEqual(MessageContentParser.parse(type: 10002, rawContent: raw).displayText, "\"小林\"邀请\"小王、小陈\"加入了群聊")
    }

    func testTypedFirstLineIsNotASender() {
        XCTAssertNil(MessageContentParser.splitGroupSenderPrefix("通知:\n明天开会").senderWxid)
        XCTAssertEqual(MessageContentParser.splitGroupSenderPrefix("wxid_a-1:\n通知:\n明天").body, "通知:\n明天")
        XCTAssertEqual(MessageContentParser.splitGroupSenderPrefix("25984@openim:\n你好").senderWxid, "25984@openim")
    }
}
