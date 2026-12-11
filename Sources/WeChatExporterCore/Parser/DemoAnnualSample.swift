import Foundation
import SQLite3

/// A deterministic, made-up year (2026) of private and group chats for previewing the annual report.
/// Every name and message here is fictional.
enum DemoAnnualSample {
    static let year = 2026
    static let familyGroupID = "70213344556@chatroom"

    static let people: [(key: String, wxid: String, nick: String, remark: String)] = [
        ("me", "wxid_me_0001", "林远", ""),
        ("alice", "wxid_alice_01", "Alice Chen", "产品-林夕"),
        ("bob", "wxid_bob_02", "张博", "架构-张博"),
        ("carol", "wxid_carol_03", "Carol", ""),
        ("dave", "wxid_dave_04", "老陈", "测试-老陈"),
        ("emma", "wxid_emma_05", "小美", "运营-Emma"),
        ("mom", "wxid_mom_06", "幸福一家", "老妈"),
        ("xu", "wxid_xu_07", "许然", "大学室友-许然"),
        ("dad", "wxid_dad_08", "林建国", "老爸"),
        ("uncle", "wxid_uncle_09", "王舅", "舅舅")
    ]

    static func wxid(_ key: String) -> String {
        people.first { $0.key == key }!.wxid
    }

    // MARK: - contact.db / session.db additions

    static func augmentContactDB(at url: URL) throws {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else { return }
        defer { sqlite3_close(db) }
        for p in people where ["mom", "xu", "dad", "uncle"].contains(p.key) {
            DemoDatasetBuilder.insertRow(db, sql: "INSERT OR IGNORE INTO contact (username, nick_name, remark, alias, small_head_url) VALUES (?, ?, ?, '', '')", strings: [p.wxid, p.nick, p.remark])
        }
        DemoDatasetBuilder.insertRow(db, sql: "INSERT INTO contact (username, nick_name, remark, alias, small_head_url) VALUES (?, ?, '', '', '')", strings: [familyGroupID, "相亲相爱一家人"])
        DemoDatasetBuilder.insertChatRoom(db, username: familyGroupID, owner: wxid("dad"), ext: ChatRoomProtobufParser.encodeExtBuffer(members: [
            .init(wxid: wxid("me"), groupNickname: "远远"),
            .init(wxid: wxid("mom"), groupNickname: "妈妈"),
            .init(wxid: wxid("dad"), groupNickname: "爸爸"),
            .init(wxid: wxid("uncle"), groupNickname: "大舅")
        ]))
    }

    static func augmentSessionDB(at url: URL) throws {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else { return }
        defer { sqlite3_close(db) }
        DemoDatasetBuilder.exec(db, "INSERT OR REPLACE INTO SessionTable VALUES ('\(familyGroupID)', 1796860800, '妈妈：周末回来吃饭，给你炖了排骨汤');")
    }

    // MARK: - Conversation scripts

    struct Script {
        let username: String
        let isGroup: Bool
        let sessionsPerQuarter: Int
        /// Relative weights for each hour of the day.
        let hours: [Int: Int]
        let weekdaysOnly: Bool
        /// Four quarters, each a list of threads; a thread is a list of "key:text" lines.
        let quarters: [[[String]]]
        /// Extra message kinds sprinkled in: sticker / image / voice probability per session.
        let mediaChance: Double
    }

    static let workHours: [Int: Int] = [9: 3, 10: 6, 11: 6, 12: 2, 14: 6, 15: 7, 16: 6, 17: 5, 18: 3, 19: 2, 21: 2, 22: 2, 23: 1]
    static let friendHours: [Int: Int] = [12: 2, 18: 2, 19: 3, 20: 5, 21: 6, 22: 7, 23: 6, 0: 4, 1: 2, 2: 1]
    static let familyHours: [Int: Int] = [7: 3, 8: 3, 12: 3, 18: 3, 19: 5, 20: 6, 21: 4, 22: 2]

    static func scripts(groupIDs: (work: String, hiking: String, ai: String)) -> [Script] {
        [
            Script(username: wxid("alice"), isGroup: false, sessionsPerQuarter: 38, hours: workHours, weekdaysOnly: true, quarters: [
                [["alice:年后第一件事，导出工具 v1.0 的需求评审定在周三下午", "me:收到，我先把按群导出和时间筛选的技术方案整理出来", "alice:PRD 我今晚更新，重点是 JSON 和 Markdown 两种格式"],
                 ["me:需求评审的结论我同步到文档了，排期大概六周", "alice:六周有点紧，能不能先砍掉 CSV 导出？", "me:CSV 很简单，半天就能做完，建议保留"],
                 ["alice:老板问能不能支持微信 4.2，现在用户基本都升级了", "me:4.2 改了加密方式，需要重新做提密流程，我评估一下工作量", "alice:好，周五前给我一个结论"],
                 ["me:提密方案验证通过了，不用改原版微信，也不用关 SIP", "alice:太好了！这个是最大的风险点", "alice:我把排期更新一下，三月底出第一个可用版本"]],
                [["alice:下周二去杭州见客户，演示导出工具，你跟我一起去吧", "me:可以，我准备一份演示数据，避免用真实聊天记录", "alice:对，隐私这块客户特别在意"],
                 ["alice:杭州客户反馈很好，他们想要离线 HTML 导出，可以直接搜索", "me:HTML 我做成微信气泡样式，单文件、离线可用", "alice:再加一个深色模式吧"],
                 ["me:Beta 版发给 20 个内测用户了", "alice:有三个用户反馈群昵称显示不对", "me:应该是跨分片 Name2Id 的问题，我今晚排查"],
                 ["me:群昵称的问题修好了，原因是不同分片的 ID 映射不一样", "alice:内测用户确认没问题了，辛苦！"]],
                [["alice:有用户说导出的群聊少了最近两天的消息", "me:应该是 WAL 文件没合并，最新消息还在 db-wal 里", "alice:这个优先级最高，本周能修吗"],
                 ["me:WAL 增量帧合并做完了，最新消息都能导出来", "alice:我让老陈安排一轮回归测试"],
                 ["alice:暑期版本要不要做个年度总结功能？用户呼声挺高", "me:可以做，统计和关键词都能在本地完成，内容总结用端侧模型", "alice:隐私上一定要全程离线"],
                 ["alice:九月发布会的演示脚本我写好了，你看看技术部分", "me:技术部分我改了两处，把解密速度的数据更新了"]],
                [["alice:十月版本冻结，大家只修 bug 不加新功能", "me:收到，年度总结的网页动画我再打磨一下", "alice:网页要够好看，用户会截图分享"],
                 ["me:年度总结做好了，支持私聊和群聊，内容摘要全在本机生成", "alice:效果太惊艳了！下周给老板演示"],
                 ["alice:年终复盘会定在 12 月 15 号，每人讲 10 分钟", "me:我准备讲解密引擎和年度总结两部分", "alice:顺便想想 2027 年的规划"],
                 ["alice:2027 年想做 Windows 版本，你怎么看", "me:核心库可以复用，界面需要重写，我先做个技术调研"]]
            ], mediaChance: 0.15),

            Script(username: wxid("mom"), isGroup: false, sessionsPerQuarter: 24, hours: familyHours, weekdaysOnly: false, quarters: [
                [["mom:春节回家的车票买好了吗？", "me:买好了，腊月二十六的高铁，下午三点到", "mom:好，你爸去车站接你"],
                 ["mom:这两天降温了，记得穿秋裤", "me:知道啦，公司暖气挺足的", "mom:那也要注意，别感冒了"],
                 ["mom:年后回去带点腊肉和香肠，我都给你装好了", "me:太多了吃不完，少装点", "mom:吃不完分给同事"],
                 ["me:到了，平安到家", "mom:好，早点休息，别熬夜"]],
                [["mom:体检报告出来了没有？", "me:出来了，都挺正常的，就是有点缺维生素D", "mom:多晒太阳，周末别老在家待着"],
                 ["mom:你外婆说想你了，有空给她打个视频", "me:好，周六晚上我给外婆打视频"],
                 ["mom:端午节回不回来？", "me:端午要加班，中秋一定回去", "mom:那给你寄点粽子"],
                 ["me:粽子收到了，同事都说好吃", "mom:下次多寄点"]],
                [["mom:天太热了，空调别开太低", "me:嗯，开 26 度", "mom:晚上睡觉盖好肚子"],
                 ["mom:国庆回家吗？你表妹结婚", "me:回！国庆第一天就到", "mom:好，我跟你舅说一声"],
                 ["mom:你爸最近血压有点高，我让他少吃咸的", "me:让爸每天量一下血压，我买了个电子血压计寄回去", "mom:你别乱花钱"],
                 ["me:血压计到了吗？", "mom:到了，你爸天天在量，挺好用的"]],
                [["mom:天冷了，给你织了件毛衣，寄过去了", "me:收到了，很暖和，谢谢妈", "mom:合身就好"],
                 ["mom:今年过年在家待几天？", "me:请了年假，能待十天", "mom:那太好了，我列个菜单"],
                 ["mom:周末回来吃饭，给你炖了排骨汤", "me:好，周六中午到"],
                 ["mom:工作别太累了，身体最重要", "me:知道了，最近项目忙完就轻松了"]]
            ], mediaChance: 0.35),

            Script(username: wxid("carol"), isGroup: false, sessionsPerQuarter: 16, hours: friendHours, weekdaysOnly: false, quarters: [
                [["carol:我入了一台富士 X100，扫街神器", "me:羡慕！成片色彩怎么样？", "carol:胶片模拟太好看了，周末一起去胡同扫街？"],
                 ["carol:周末胡同扫街的照片发你了", "me:那张夕阳下的鸽子绝了", "carol:哈哈那张我也最喜欢"],
                 ["me:想学胶片冲洗，你有推荐的暗房吗", "carol:798 那边有一家，可以自己冲"]],
                [["carol:春天去颐和园拍玉兰吧", "me:好，周六早上六点去，人少光线好", "carol:那得五点起床"],
                 ["carol:我的照片入选了一个小型摄影展！", "me:太厉害了！开幕那天我一定去", "carol:五月二十号开幕"],
                 ["me:摄影展布展需要帮忙吗", "carol:需要，帮我挂一下相框"]],
                [["carol:想去坝上拍秋天的白桦林", "me:九月底最好看，我们自驾去", "carol:我来查一下住宿"],
                 ["carol:坝上的民宿订好了，九月二十七号出发", "me:我负责开车，你负责找机位"],
                 ["me:坝上的星空照片我修好了", "carol:银河拍得好清楚，可以投稿了"]],
                [["carol:年底想做一本今年的摄影集", "me:好主意，我帮你排版", "carol:选了八十张，帮我挑挑"],
                 ["me:摄影集排版初稿发你了", "carol:封面用坝上的白桦林那张吧"],
                 ["carol:摄影集印出来了，送你一本", "me:太有纪念意义了"]]
            ], mediaChance: 0.55),

            Script(username: wxid("xu"), isGroup: false, sessionsPerQuarter: 20, hours: friendHours, weekdaysOnly: false, quarters: [
                [["xu:今年一起报名半程马拉松吧", "me:我现在跑五公里都喘，能行吗", "xu:还有三个月，每周跑三次肯定行"],
                 ["xu:今天跑了十公里，配速六分", "me:我跑了七公里，膝盖有点疼", "xu:换双好点的跑鞋"],
                 ["me:跑鞋买了，确实舒服多了", "xu:周六早上奥森一起跑"]],
                [["xu:半马完赛！两小时零五分", "me:我两小时十二分，终于跑完了", "xu:明年冲两小时以内"],
                 ["xu:我买房了！在通州，明年交房", "me:恭喜恭喜！得请客", "xu:等装修好请你来暖房"],
                 ["xu:装修预算超了，头疼", "me:先把水电做好，软装可以慢慢添"]],
                [["xu:九月我结婚，你来当伴郎吧", "me:必须的！需要我准备什么", "xu:帮我想想接亲的游戏"],
                 ["me:接亲游戏想了五个，发你看看", "xu:第三个太狠了哈哈，留着"],
                 ["xu:婚礼顺利结束，谢谢兄弟", "me:新婚快乐！你今天特别帅"]],
                [["xu:新房装修好了，周末来暖房", "me:好，我带瓶红酒过去", "xu:叫上宿舍其他几个人"],
                 ["xu:年底宿舍聚会定在十二月二十号", "me:没问题，地点你来定"],
                 ["me:今年跑步一共跑了八百公里", "xu:我九百，明年一起跑全马"]]
            ], mediaChance: 0.3),

            Script(username: wxid("bob"), isGroup: false, sessionsPerQuarter: 12, hours: workHours, weekdaysOnly: false, quarters: [
                [["bob:Swift 6 的严格并发检查，你们项目开了吗", "me:开了，改了两百多个警告", "bob:我们也在迁移，Sendable 太折磨了"],
                 ["bob:SQLCipher 4 的 HMAC 校验你是怎么做的", "me:每页末尾 64 字节，用派生出来的 MAC 密钥验证", "bob:学到了"]],
                [["bob:我的开源项目破一千 star 了", "me:恭喜！是那个 SQLite 工具吗", "bob:对，最近好多人提 PR"],
                 ["me:WCDB 的 Zstd 压缩字段你遇到过吗", "bob:遇到过，要看 WCDB_CT 那一列判断"]],
                [["bob:苹果的端侧大模型你试过吗", "me:试过，总结中文聊天效果还不错，上下文比较短", "bob:可以分段总结再合并"],
                 ["bob:下个月有个技术大会，一起去听？", "me:好，我对端侧 AI 那场比较感兴趣"]],
                [["bob:年底了，你们团队招人吗", "me:在招一个客户端开发，你有推荐吗", "bob:我有个前同事挺合适，推给你"],
                 ["me:你推荐的那个同学面试通过了", "bob:太好了，请我吃饭"]]
            ], mediaChance: 0.1),

            Script(username: groupIDs.work, isGroup: true, sessionsPerQuarter: 40, hours: workHours, weekdaysOnly: true, quarters: [
                [["alice:今天下午三点需求评审，大家准时参加", "bob:收到", "dave:收到", "me:我讲一下提密方案"],
                 ["bob:解密模块的单元测试补齐了，覆盖率百分之八十五", "me:辛苦，我来写导出部分的测试", "dave:测试环境我搭好了"],
                 ["dave:发现一个 bug，表情消息导出成了乱码", "me:我看一下，应该是 XML 解析漏了", "carol:顺便看下表情的图标显示"],
                 ["alice:三月底的里程碑，大家进度怎么样", "me:导出功能完成百分之九十", "bob:解密引擎完成了"]],
                [["carol:HTML 导出的气泡样式设计稿更新了", "me:深色模式也有吗", "carol:有，两套配色"],
                 ["dave:Beta 版回归测试通过，可以发内测", "alice:好，今天就发给内测用户", "me:我写一份更新说明"],
                 ["bob:跨分片的 Name2Id 映射有问题，同一个人在不同分片 ID 不一样", "me:对，必须按分片单独加载", "dave:我加一个专门的测试用例"],
                 ["alice:杭州客户的需求整理好了，大家看下", "carol:离线搜索的交互我来设计"]],
                [["dave:WAL 合并修复验证通过，最新消息都能导出", "alice:太好了，这个问题用户反馈最多", "me:顺便优化了解密速度"],
                 ["alice:年度总结功能立项了，九月开始做", "carol:我来做网页的视觉设计，要够绚丽", "me:统计部分我来，数据全部本地计算"],
                 ["bob:发布会的服务器我准备好了", "alice:演示用演示数据，不要用真实聊天", "dave:收到"],
                 ["me:今晚上线，大家辛苦了", "alice:上线顺利！", "bob:辛苦辛苦"]],
                [["alice:版本冻结，只修 bug", "dave:目前还有三个已知问题", "me:今天都修掉"],
                 ["carol:年度总结的封面动画改好了，大家看看", "bob:星空效果太酷了", "me:我把月度图表的动画也加上了"],
                 ["alice:年终复盘会安排在十二月十五号", "dave:我准备测试数据的总结", "me:我讲技术部分"],
                 ["alice:2027 年计划做 Windows 版本", "bob:我可以负责跨平台的核心库", "me:先做技术调研"]]
            ], mediaChance: 0.25),

            Script(username: groupIDs.hiking, isGroup: true, sessionsPerQuarter: 10, hours: friendHours, weekdaysOnly: false, quarters: [
                [["emma:周六去爬香山，有人一起吗", "me:我去", "carol:带上相机"], ["emma:下雪了，周末去拍雪景", "carol:去慕田峪长城吧"]],
                [["emma:五一去爬泰山，夜爬看日出", "me:报名！", "carol:我负责拍照"], ["emma:泰山日出照片发群里了", "me:太震撼了"]],
                [["emma:天太热了，暑假暂停徒步", "carol:可以去海边"], ["emma:国庆去坝上吗", "carol:我和林远已经订好了"]],
                [["emma:年底最后一次徒步，走香山北线", "me:去，带上暖宝宝"], ["emma:今年一共徒步十二次，明年继续", "carol:明年去川西"]]
            ], mediaChance: 0.5),

            Script(username: groupIDs.ai, isGroup: true, sessionsPerQuarter: 12, hours: friendHours, weekdaysOnly: false, quarters: [
                [["bob:新出的开源模型能在本地跑了", "emma:需要多大显存", "me:Mac 的统一内存跑起来挺快"], ["me:分享一个本地知识库的方案", "bob:可以把聊天记录导出来做知识库"]],
                [["emma:有没有好用的 AI 写周报工具", "me:导出的 JSON 直接给本地模型生成周报", "bob:效果怎么样"], ["bob:苹果开放了端侧大模型接口", "me:可以离线做总结了"]],
                [["me:端侧模型的上下文只有几千字，长聊天要分段总结", "bob:先分段总结再合并", "emma:学到了"], ["emma:AI 生成的总结会不会编造内容", "me:要限定只能用原文里的信息"]],
                [["bob:年度回顾：今年开源模型进步太快了", "emma:明年会更卷"], ["me:做了一个微信年度总结，全程本地生成", "bob:求开源", "emma:已收藏"]]
            ], mediaChance: 0.15),

            Script(username: familyGroupID, isGroup: true, sessionsPerQuarter: 22, hours: familyHours, weekdaysOnly: false, quarters: [
                [["dad:大年三十晚上在舅舅家吃年夜饭", "uncle:欢迎欢迎，菜都准备好了", "me:我带两瓶酒"],
                 ["uncle:新年快乐！祝大家身体健康", "mom:新年快乐", "me:给大家拜年了"],
                 ["mom:元宵节在家吃汤圆", "dad:我买了芝麻馅的"]],
                [["mom:外婆八十大寿，五一一起聚餐", "uncle:饭店我来订", "me:我订好蛋糕"],
                 ["dad:今天钓到一条大鱼", "uncle:晚上来我家炖了吃", "mom:你们爷俩就知道钓鱼"]],
                [["mom:中秋节都回来吃饭", "me:我中秋请假回去", "uncle:我带月饼"],
                 ["uncle:表妹十月二号结婚，大家都来", "dad:一定到", "me:我国庆第一天就回去"]],
                [["dad:今年冬天冷，大家注意保暖", "mom:我给远远织了毛衣"],
                 ["mom:年货清单：腊肉、香肠、对联", "dad:对联我来写", "me:我在网上买点坚果"],
                 ["uncle:明年过年来我家，热闹热闹", "mom:好呀"]]
            ], mediaChance: 0.4)
        ]
    }

    // MARK: - Shard generation

    struct SplitMix64 {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
        mutating func double() -> Double { Double(next() >> 11) / Double(1 << 53) }
        mutating func int(_ range: ClosedRange<Int>) -> Int { range.lowerBound + Int(next() % UInt64(range.count)) }
    }

    static func buildShard(at url: URL, groupIDs: (work: String, hiking: String, ai: String)) throws {
        let db = try DemoDatasetBuilder.createSQLCipherReadyDB(at: url)
        defer { sqlite3_close(db) }
        DemoDatasetBuilder.exec(db, "CREATE TABLE Name2Id (user_name TEXT PRIMARY KEY);")
        var name2id: [String: Int64] = [:]
        for (i, p) in people.enumerated() {
            DemoDatasetBuilder.insertRow(db, sql: "INSERT INTO Name2Id (user_name) VALUES (?)", strings: [p.wxid])
            name2id[p.wxid] = Int64(i + 1)
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone.current
        let lastDay = calendar.date(from: DateComponents(year: year, month: 12, day: 9))!
        var rng = SplitMix64(state: 20261209)
        var serverID: Int64 = 900_000

        DemoDatasetBuilder.exec(db, "BEGIN;")
        for script in scripts(groupIDs: groupIDs) {
            let table = "Msg_\(WeChatDatabaseReader.md5Hex(script.username))"
            DemoDatasetBuilder.createMsgTable(db, name: table)
            var rows: [(ts: Int64, sender: String, type: Int, body: String)] = []

            for (q, threads) in script.quarters.enumerated() {
                let qStart = calendar.date(from: DateComponents(year: year, month: q * 3 + 1, day: 1))!
                let qEnd = min(calendar.date(from: DateComponents(year: year, month: q * 3 + 4, day: 1))!, lastDay)
                let days = max(1, calendar.dateComponents([.day], from: qStart, to: qEnd).day!)
                for s in 0..<script.sessionsPerQuarter {
                    var day = calendar.date(byAdding: .day, value: rng.int(0...(days - 1)), to: qStart)!
                    if script.weekdaysOnly {
                        while calendar.isDateInWeekend(day) { day = calendar.date(byAdding: .day, value: 1, to: day)! }
                        if day >= qEnd { continue }
                    }
                    let hour = pickHour(script.hours, &rng)
                    var ts = Int64(day.timeIntervalSince1970) + Int64(hour * 3600 + rng.int(0...3500))
                    // Every thread appears at least once per quarter, the rest are repeats with slight variation.
                    let thread = threads[s < threads.count ? s : rng.int(0...(threads.count - 1))]
                    for line in thread {
                        let parts = line.split(separator: ":", maxSplits: 1).map(String.init)
                        rows.append((ts, parts[0], 1, parts[1]))
                        ts += Int64(rng.int(20...240))
                    }
                    if rng.double() < script.mediaChance {
                        let who = rng.double() < 0.5 ? "me" : (thread.first?.split(separator: ":").first.map(String.init) ?? "me")
                        let roll = rng.double()
                        if roll < 0.45 {
                            rows.append((ts, who, 47, "<msg><emoji md5=\"\(String(format: "%08x", rng.next() & 0xffffffff))\" len=\"2048\" /></msg>"))
                        } else if roll < 0.8 {
                            rows.append((ts, who, 3, "<msg><img md5=\"\(String(format: "%08x", rng.next() & 0xffffffff))\" length=\"204800\" /></msg>"))
                        } else {
                            rows.append((ts, who, 34, "<msg><voicemsg voicelength=\"\(rng.int(2000...40000))\" /></msg>"))
                        }
                    }
                    if rng.double() < 0.12 {
                        let emoji = ["[破涕为笑]", "[强]", "[抱拳]", "😂", "[OK]", "👍", "[愉快]"][rng.int(0...6)]
                        rows.append((ts + 30, "me", 1, ["哈哈哈\(emoji)", "好的\(emoji)", "没问题\(emoji)", "太棒了\(emoji)"][rng.int(0...3)]))
                    }
                }
            }

            // Spring Festival red packets in the family group (Chinese New Year 2026: February 17).
            if script.username == familyGroupID {
                let eve = calendar.date(from: DateComponents(year: year, month: 2, day: 16, hour: 20))!
                for (i, who) in ["dad", "uncle", "mom", "me", "uncle", "dad"].enumerated() {
                    rows.append((Int64(eve.timeIntervalSince1970) + Int64(i * 600), who, 49,
                                 "<msg><appmsg><title>恭喜发财，大吉大利</title><type>2001</type></appmsg></msg>"))
                }
            }

            rows.sort { $0.ts < $1.ts }
            for (i, row) in rows.enumerated() {
                serverID += 1
                let senderWxid = wxid(row.sender)
                let isSelf = row.sender == "me"
                let body = (script.isGroup && !isSelf) ? "\(senderWxid):\n\(row.body)" : row.body
                DemoDatasetBuilder.insertMsg(db, table: table, localID: Int64(i + 1), serverID: serverID, type: row.type,
                                             senderID: name2id[senderWxid] ?? 0, ts: row.ts, status: isSelf ? 2 : 4, text: body)
            }
        }
        DemoDatasetBuilder.exec(db, "COMMIT;")
    }

    static func pickHour(_ weights: [Int: Int], _ rng: inout SplitMix64) -> Int {
        let total = weights.values.reduce(0, +)
        var roll = rng.int(0...(total - 1))
        for (hour, w) in weights.sorted(by: { $0.key < $1.key }) {
            if roll < w { return hour }
            roll -= w
        }
        return 20
    }
}
