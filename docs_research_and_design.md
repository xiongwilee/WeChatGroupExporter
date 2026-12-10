# macOS 微信聊天记录导出应用：GitHub 深度调研与架构设计报告

> [!IMPORTANT]
> **本机环境实测发现**：当前机器为 **macOS 26.5.1 (Apple Silicon / `arm64`)**，本地安装的微信版本为 **`4.2.0`**。这一版本属于微信 4.1+ 新代际加密架构，GitHub 上大量早期 3.x / 4.0.3.80 的旧方案已不适用，下文所有架构决策均围绕 **WeChat 4.1 / 4.2 (`arm64`)** 实况展开，并向下兼容 4.0 / 3.x。

---

## 一、GitHub 开源生态深度调研

通过对 GitHub 上活跃度最高、针对 macOS 与微信 4.x 适配最深的 10+ 开源项目进行横向对比，目前社区方案可分为四大流派：

| 项目（GitHub） | 语言 / 形态 | macOS 支持现状 | 微信版本兼容 | 核心取密方式 | 导出格式 / 亮点 | 主要局限 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **`sjzar/chatlog`** | Go / CLI + TUI + HTTP/MCP | 支持 macOS，但新版受限 | 3.x ~ **4.0.3.80** | 进程内存特征扫描 | 明文 SQLite、HTTP API、MCP | **macOS ≥ 4.0.3.80 失效**（需降级客户端或关 SIP） |
| **`anpingjing/wechat-chatlog-decrypt-export`** | Python + C / CLI + 报告 | **深度支持 Apple Silicon** | **4.0 / 4.1.x+** | **私有调试副本** + 启动期 `CCKeyDerivationPBKDF` 捕获 | JSON / HTML / 可视化分析 | 命令行工具，无原生 Mac GUI |
| **`Thearas/wechat-db-decrypt-macos`** | Python / C / LLDB | **专攻 macOS `arm64`** | **4.1.x+** | 调试捕获口令 + PBKDF2 派生 + HMAC 验真 | 解密为标准 SQLite | 仅做解密层，无群聊筛选与导出 UI |
| **`TANGandXUE/wcdb-key-tool`** | C / Python（跨平台） | 支持 macOS | **4.1+ / 4.2** | 捕获 Passphrase → 按每库 Salt 派生 SQLCipher4 密钥 | 生成全库密钥映射 | 仅密钥提取工具 |
| **`tomqiaozc/wx-dump-mac`** | Python + Vue WebUI | 专为 macOS 设计 | 3.x / 4.x | 需对 `/Applications/WeChat.app` 原地重签名 + 内存扫描 | HTML / JSON / CSV / ZIP | 原地重签名会破坏官方签名、影响截图/录屏权限 |
| **`328336690/wechat-decrypt`** | Python + C (`mach_vm_read`) | 社区分支支持 macOS | 4.0 / 4.1 | `find_all_keys_macos` 扫描 + WAL 实时增量监听 | 明文库 + WebUI + MCP | 主线偏向 Windows；4.1+ 纯内存扫描易命中率下降 |
| **`hicccc77/WeFlow`** | 桌面端（Electron / Web） | 跨平台（macOS 适配波动） | 3.x / 4.x | 内存提密 / 外部导入 | HTML / JSON / MD / TXT / Excel / CSV | 对新版 Mac 微信小版本跟进有延迟 |
| **`Wxw-Gu/TraceMemo` (迹忆)** | 跨平台桌面端 | 支持 Apple Silicon / Intel | 3.x / 4.x | 本地取密 + AI 检索 | HTML / Word / CSV / 群日报 | 体量重，偏个人记忆与 AI 问答 |
| **`punk2898/wechat-group-stats`** & **`kbwzy/wechat-group-daily-report`** | Python 专项解析 | 通用（读解密库） | **4.x** | 依赖解密后的 `db_storage` | 群聊统计、群昵称映射、日报 | 完整揭示了 4.x `chat_room` / `Name2Id` / `WCDB_CT` 踩坑细节 |
| **`BlueMatthew/WechatExporter`** | C++ 原生桌面端 | 稳定支持 macOS | 任意 iOS 微信 | **读取 Finder/iTunes iOS 备份**（无需破解 Mac 微信） | HTML / PDF / TXT | 依赖 iPhone 整机备份，无法直接读 Mac 本地微信 |

### 核心调研结论
1. **为什么不能直接套用 `sjzar/chatlog` 等旧方案？**
   - 微信 **4.1+ / 4.2** 在 macOS 上已**不再把明文 raw key 长期驻留在进程内存中**，且传统 `sqlite3_key` 断点常出现 0 hits。
   - 最新实测有效的技术路线是：**私有调试副本（不修改原版 `/Applications/WeChat.app`、无需关闭 SIP）+ 拦截系统 `CCKeyDerivationPBKDF` 派生参数 + 首页 HMAC-SHA512 验真**，输出每库独立的密钥表 `all_keys.json`。
2. **UI 自动化（模拟滚屏）vs 数据库解密对比**
   - UI 自动化（如 `wechat-media-exporter`）只能抓可见文字或触发批量存图，无法保证精确时间戳、发送者原始 `wxid`、引用关系与万级历史消息完整性；
   - **本地只读数据库解密（含 WAL 帧合并）**是唯一同时满足「按群精准筛选」「不加密明文」「字段 100% 完整」的工程方案。

---

## 二、WeChat 4.x（含 4.2.0）macOS 存储与解密核心原理

### 1. 数据目录与核心库布局
macOS 微信 4.x 数据位于容器目录：
```text
~/Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files/<account_dir>/db_storage/
├── contact/contact.db          # 联系人、群元信息（contact / chat_room / chatroom_member）
├── session/session.db          # 会话列表、最近消息时间、群会话索引
└── message/
    ├── message_0.db (+ -wal)   # 分片消息库（内含各会话 Msg_<md5> 表与 Name2Id 表）
    ├── message_1.db (+ -wal)
    └── biz_message_0.db        # 公众号消息
```
*(3.x 历史路径位于 `~/Library/Containers/com.tencent.xinWeChat/Data/Library/Application Support/com.tencent.xinWeChat/<ver>/<uuid>/Message/`，采用 SQLCipher 3：Page 1024 / PBKDF2-HMAC-SHA1 64,000 / HMAC-SHA1。)*

### 2. SQLCipher 4 加密与 WAL 帧解密规格
WeChat 4.x 使用 WCDB 封装的 **SQLCipher 4**，每个 `.db` 拥有独立 Salt 与密钥：

- **Page Size**：`4096` 字节
- **Reserve 区**：每页末尾 `80` 字节 = `16B IV` + `64B HMAC-SHA512`
- **加密算法**：`AES-256-CBC`
- **密钥派生**：`PBKDF2-HMAC-SHA512`，迭代 **`256,000`** 次，Salt 取自该 `.db` 第 1 页前 16 字节
- **HMAC 子密钥派生**：`mac_salt = salt XOR 0x3a`，`PBKDF2-HMAC-SHA512(enc_key, mac_salt, iter=2, dklen=32)`
- **关键坑点 — `.db-wal` 增量帧合并**：
  - 微信运行时，最新产生的群聊消息写在 `.db-wal` 而非主库 `.db`；
  - 若只解密 `.db`，最近数小时甚至数天的群消息会丢失；
  - 必须读取 `.db-wal`（32B 文件头 + 若干「24B 帧头 + 4096B 加密页」），校验当前写入周期的 frame salt，复用主库 `enc_key` 与每页 `[4016:4032]` 的 IV 解密后，按页号覆盖拼装到临时明文 SQLite 中。

### 3. 保证「按群导出 & 信息完整」的 4 个核心解析环节

1. **群列表与群名聚合**：
   - 从 `contact.db` 的 `contact` 表筛选 `username LIKE '%@chatroom'`，联合 `chat_room` 表与 `session.db` 获取群名称（`remark > nick_name > 成员名拼接兜底`）、群主、成员数及最后活跃时间。
2. **群消息定位（跨分片检索）**：
   - 计算群 ID 的 MD5：`table_name = "Msg_" + md5(chatroom_username)`；
   - 遍历全部 `message_*.db` 查找该表，按 `sort_seq` / `create_time` 严格排序。
3. **WCDB Zstd 透明解压**：
   - 检查 `WCDB_CT_message_content`（及 `WCDB_CT_source`）：值为 `4` 时调用 **Zstd** 解压二进制载荷，再转 UTF-8。
4. **发送者零错位溯源链（最关键防踩坑点）**：
   - `real_sender_id` **仅在当前分片库 `message_N.db` 内的 `Name2Id.rowid` 有效**，绝对不能跨分片映射；
   - 同时解析群消息体前缀 `wxid_xxx:\n...` 做双重校验；
   - 映射 `contact.db` 获取完整发送者元数据，显示名按 `remark > nick_name > alias > username` 优先级输出，同时在结构化字段中保留原始 `wxid`、`remark`、`nick_name`、群内昵称（若 `chat_room.ext_buffer` Protobuf 可解出）。
5. **全消息类型结构化还原**：
   - 文本 (`1`)、图片 (`3`)、语音 (`34`)、视频 (`43`)、表情 (`47`)、位置 (`48`)、复合 XML 消息 (`49`：引用回复、链接卡片、文件、小程序、合并转发记录)、系统消息 (`10000`/`10002`：入群、撤回、拍一拍)。

---

## 三、推荐的 macOS 应用架构设计

```mermaid
flowchart TD
    subgraph UI["macOS 原生桌面端 (SwiftUI)"]
        A["数据源 & 密钥向导\n(自动检测本机微信 / 私有副本提密 / 导入密钥或明文库)"]
        B["群聊浏览器\n(搜索群名 · 按群多选 · 时间范围筛选 · 消息预览)"]
        C["导出任务引擎\n(不加密明文输出 · 进度条 · 导出历史)"]
    end

    subgraph Engine["本地只读核心引擎 (全离线 · 零修改原库)"]
        D["私有副本提密器\n(临时副本 + get-task-allow + LLDB 捕获 CCKeyDerivationPBKDF)"]
        E["SQLCipher 4 + WAL 解密器\n(CommonCrypto AES-256-CBC + HMAC-SHA512 验真)"]
        F["WCDB 消息解析器\n(Zstd 解压 · Name2Id 局部映射 · XML/Protobuf 解析)"]
    end

    subgraph Output["无加密明文导出产物"]
        G["JSON (完整原始元数据 · 便于二次分析/AI)"]
        H["Markdown (人类可读 · 适合知识库/Obsidian)"]
        I["HTML (单文件自包含 · 微信气泡排版 + 搜索)"]
        J["CSV (Excel 直接打开统计)"]
    end

    A --> D --> E
    A -->|"已有密钥 / 明文库"| E
    E --> F --> B --> C
    C --> G & H & I & J
```

### 安全与可靠性设计原则
- **100% 本地离线**：绝不联网上传任何密钥或聊天记录。
- **零侵入只读**：只拷贝加密 `.db` / `.db-wal` 到应用私有临时工作区解密，绝不写入微信原始容器目录；提密仅使用临时私有副本，**绝不修改 `/Applications/WeChat.app`**，也**不要求用户关闭 SIP**。
- **双通道防卡死**：既提供「一键辅助提密」，也支持「手动导入 `all_keys.json` 或已解密的 SQLite 目录」，确保微信未来小版本升级时应用依然可用。
- **可测试可验证**：内置合成测试数据库生成与自动化单测，完整验证 SQLCipher 4 加解密、WAL 帧合并、Zstd 解压、群发送者溯源和全格式导出。
