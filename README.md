# WeChatGroupExporter (macOS 原生版)

原生 SwiftUI 开发的 macOS 微信群聊记录导出应用，专为 **macOS Apple Silicon / Intel** 与 **微信 4.2 / 4.x / 3.x** 设计。

## 核心特性

1. **按群精准导出**：
   - 自动扫描全部群聊（`@chatroom` / `@im.chatroom`），支持按群名、成员、群 ID 搜索，支持勾选单个或多个群聊批量导出。
   - 支持按日期区间、发送者、关键词预览筛选。
2. **100% 不加密纯明文输出**：
   - **JSON (`chat.json`)**：完整元数据（含群成员列表、统计摘要、`encrypted: false`、发送者 `wxid`/备注/昵称/群内昵称、ISO+本地时间、Unix 时间戳、引用/链接/文件结构化字段）。
   - **Markdown (`chat.md`)**：按日期分组，适合 Obsidian / Notion / 本地知识库。
   - **离线 HTML (`chat.html`)**：单文件自包含微信气泡排版，内置前端搜索、按发送者/消息类型筛选、深浅色自适应。
   - **CSV (`chat.csv`)**：UTF-8 BOM 编码，Excel 打开中文无乱码。
3. **信息完整零错位**：
   - 原生 Swift + Apple `CommonCrypto` 实现 **SQLCipher 4**（PBKDF2-HMAC-SHA512 256,000 次迭代 + AES-256-CBC + HMAC-SHA512 验真）与 **SQLCipher 3** 解密。
   - 支持 **`.db-wal` 加密增量帧解密与事务合并**，避免丢失最新群消息。
   - 支持 **WCDB Zstd 字段压缩 (`WCDB_CT_message_content = 4`)** 解压。
   - 严格按消息分片（`message_0.db`, `message_1.db`...）独立加载局部 `Name2Id`，结合 `chat_room.ext_buffer` Protobuf 群昵称与 `contact.db` 备注/昵称，杜绝跨分片发送者张冠李戴。
4. **安全非侵入**：
   - 全程本地离线运行，只读拷贝解密到独立临时工作区，绝不修改微信原始数据库。
   - 提密向导采用**私有临时副本 + `CCKeyDerivationPBKDF` / `sqlite3_key` LLDB 捕获**，**绝不修改 `/Applications/WeChat.app`**，**无需关闭 SIP**，同时也支持导入外部 `all_keys.json` 或已解密目录。

## 年度总结

工具栏「年度总结」（或菜单 ⇧⌘Y）会把一整年的私聊和群聊整理成一份单文件、离线可打开的「微信年度报告」网页：一屏一章，带视差滚动；

- **全年日历**：12 个月 × 31 天的格子，随滚动一天天填满、按每天消息量着色，标出最忙的一天和最长连续聊天。
- **聊天节奏**：24 小时分布、一周每天的消息量、消息类型占比。
- **说得最多的人和群**：按消息量选出 Top N。每个人给出双方各发了多少、谁先开口、各自回复要多久、每月走势；每个群给出你的发言排名和最活跃的几个人。每个季度列出当季的话题词，并摘一条聊天原话（不改写）。
- **从数字里看到的**：只在数据确实明显时才写出的几条发现，比如周末和工作日的差别、上下半年的变化、深夜消息。
- **可选的端侧模型小结**：macOS 26 开启 Apple Intelligence 时，可以用 Apple 端侧模型给每个季度写一句小结（只依据聊天原文，全程离线，会在页面上注明）。所有数字和原话始终直接取自聊天记录。

输出到导出目录下的 `年度总结_<年份>/`，包含 `annual_report_<年份>.html` 和同名 `.json`。演示数据内置一整年的虚构样例，可以直接体验。

## 构建与运行

```bash
# 运行自动化测试（含真实 SQLCipher 4 + WAL + Zstd + 全格式导出测试）
swift test

# 直接运行 macOS 原生应用
swift run WeChatGroupExporter

# 打包为可双击运行的独立 macOS .app 应用（输出至 dist/WeChatGroupExporter.app）
chmod +x scripts/build_app.sh
./scripts/build_app.sh
open dist/WeChatGroupExporter.app
```

> **隐私与合规提示**：本工具仅用于备份与整理你本人合法拥有的本地微信聊天记录，请勿用于任何侵犯他人隐私或违反相关法律法规的用途。

## 许可证

本项目基于 [MIT 许可证](LICENSE) 开源。
