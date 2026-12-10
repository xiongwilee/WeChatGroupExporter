import Foundation

/// Handles macOS WeChat discovery, multi-format key JSON loading, batch database decryption,
/// and generating the non-invasive Private Debug Copy + LLDB key extraction workflow.
public enum KeyExtractionService {

    // MARK: - Environment & Account Discovery

    public static func inspectLocalEnvironment() -> LocalWeChatEnvironment {
        let fm = FileManager.default
        let appURL = URL(fileURLWithPath: "/Applications/WeChat.app")
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")

        var appVersion: String?
        if let data = try? Data(contentsOf: plistURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            appVersion = plist["CFBundleShortVersionString"] as? String
        }

        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        let macOSString = "\(osVer.majorVersion).\(osVer.minorVersion).\(osVer.patchVersion)"

        #if arch(arm64)
        let arch = "arm64 (Apple Silicon)"
        #else
        let arch = "x86_64 (Intel)"
        #endif

        let containerRoot = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/com.tencent.xinWeChat/Data")

        let hasFDA = (try? fm.contentsOfDirectory(atPath: containerRoot.path)) != nil
        let accounts = discoverAccounts(containerRoot: containerRoot)

        return LocalWeChatEnvironment(
            appInstalled: fm.fileExists(atPath: appURL.path),
            appVersion: appVersion,
            architecture: arch,
            macOSVersion: macOSString,
            hasFullDiskAccess: hasFDA,
            accounts: accounts
        )
    }

    public static func discoverAccounts(containerRoot: URL) -> [WeChatAccountDirectory] {
        let fm = FileManager.default
        var results: [WeChatAccountDirectory] = []

        // 1. WeChat 4.x path: .../Data/Documents/xwechat_files/<account>/db_storage/
        let v4Roots = [
            containerRoot.appendingPathComponent("Documents/xwechat_files"),
            containerRoot.appendingPathComponent("Documents/app_data/xwechat_files")
        ]
        for v4Root in v4Roots {
            guard let children = try? fm.contentsOfDirectory(at: v4Root, includingPropertiesForKeys: [.isDirectoryKey]) else {
                continue
            }
            for dir in children {
                let dbStorage = dir.appendingPathComponent("db_storage")
                guard fm.fileExists(atPath: dbStorage.path) else { continue }
                let dbs = findDatabaseFiles(under: dbStorage)
                if !dbs.isEmpty {
                    results.append(WeChatAccountDirectory(
                        accountHash: dir.lastPathComponent,
                        version: .v4,
                        rootURL: dir,
                        dbStorageURL: dbStorage,
                        databaseFiles: dbs
                    ))
                }
            }
        }

        // 2. WeChat 3.x path: .../Data/Library/Application Support/com.tencent.xinWeChat/<ver>/<uuid>/
        let v3Root = containerRoot.appendingPathComponent("Library/Application Support/com.tencent.xinWeChat")
        if let versionDirs = try? fm.contentsOfDirectory(at: v3Root, includingPropertiesForKeys: [.isDirectoryKey]) {
            for verDir in versionDirs {
                guard let accountDirs = try? fm.contentsOfDirectory(at: verDir, includingPropertiesForKeys: [.isDirectoryKey]) else {
                    continue
                }
                for accDir in accountDirs {
                    let msgDir = accDir.appendingPathComponent("Message")
                    guard fm.fileExists(atPath: msgDir.path) else { continue }
                    let dbs = findDatabaseFiles(under: accDir)
                    if !dbs.isEmpty {
                        results.append(WeChatAccountDirectory(
                            accountHash: "\(verDir.lastPathComponent)/\(accDir.lastPathComponent)",
                            version: .v3,
                            rootURL: accDir,
                            dbStorageURL: accDir,
                            databaseFiles: dbs
                        ))
                    }
                }
            }
        }

        return results
    }

    public static func findDatabaseFiles(under root: URL) -> [URL] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var dbs: [URL] = []
        for case let url as URL in enumerator {
            if url.pathExtension.lowercased() == "db" {
                dbs.append(url)
            }
        }
        return dbs.sorted { $0.path < $1.path }
    }

    // MARK: - Multi-Format Key JSON Loader

    /// Parses common community `all_keys.json` / `keys.json` / `key.txt` formats:
    /// 1. `{ "passphrase": "...", "keys": { "contact/contact.db": { "enc_key": "...", "salt": "..." } } }`
    /// 2. `{ "contact/contact.db": { "enc_key": "...", "salt": "..." }, ... }` (`wechat-decrypt` / `find_all_keys_macos`)
    /// 3. `{ "contact.db": "<64-hex-or-96-hex>", ... }`
    /// 4. `[ { "db": "contact.db", "key": "...", "salt": "..." }, ... ]`
    /// 5. Plain text file containing a single 64-hex key or passphrase
    public static func loadKeyBundle(from url: URL) throws -> WeChatKeyBundle {
        let data = try Data(contentsOf: url)
        return try parseKeyBundle(data: data)
    }

    public static func parseKeyBundle(data: Data) throws -> WeChatKeyBundle {
        if let json = try? JSONSerialization.jsonObject(with: data) {
            if let dict = json as? [String: Any] {
                var bundle = WeChatKeyBundle()
                if let ver = dict["cipher_version"] as? Int ?? dict["cipherVersion"] as? Int {
                    bundle.cipherVersion = ver
                }
                if let pass = dict["passphrase"] as? String ?? dict["master_key"] as? String ?? dict["raw_passphrase"] as? String {
                    bundle.passphrase = pass
                }
                if let defKey = dict["key"] as? String ?? dict["default_key"] as? String ?? dict["defaultRawKeyHex"] as? String {
                    bundle.defaultRawKeyHex = defKey
                }

                // Nested "keys" or "databases" object
                let mapSource = (dict["keys"] as? [String: Any])
                    ?? (dict["databases"] as? [String: Any])
                    ?? dict

                for (k, v) in mapSource {
                    if ["passphrase", "master_key", "raw_passphrase", "cipher_version", "cipherVersion", "key", "default_key", "defaultRawKeyHex"].contains(k) {
                        continue
                    }
                    if let hexStr = v as? String, hexStr.count >= 32 {
                        bundle.keys[k] = DatabaseKeyEntry(dbPath: k, encKeyHex: hexStr)
                    } else if let entryDict = v as? [String: Any] {
                        let encKey = (entryDict["enc_key"] as? String)
                            ?? (entryDict["encKeyHex"] as? String)
                            ?? (entryDict["key"] as? String)
                            ?? (entryDict["raw_key"] as? String)
                        let salt = (entryDict["salt"] as? String) ?? (entryDict["saltHex"] as? String)
                        if let encKey, !encKey.isEmpty {
                            bundle.keys[k] = DatabaseKeyEntry(dbPath: k, encKeyHex: encKey, saltHex: salt)
                        }
                    }
                }
                return bundle
            }

            if let array = json as? [[String: Any]] {
                var bundle = WeChatKeyBundle()
                for item in array {
                    let dbName = (item["db"] as? String)
                        ?? (item["db_path"] as? String)
                        ?? (item["file"] as? String)
                        ?? (item["name"] as? String)
                        ?? UUID().uuidString
                    let encKey = (item["enc_key"] as? String)
                        ?? (item["key"] as? String)
                        ?? (item["raw_key"] as? String)
                    let salt = item["salt"] as? String
                    if let encKey, !encKey.isEmpty {
                        bundle.keys[dbName] = DatabaseKeyEntry(dbPath: dbName, encKeyHex: encKey, saltHex: salt)
                    }
                }
                return bundle
            }
        }

        // Fallback: plain text key / passphrase
        if let rawText = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawText.isEmpty {
            let isHex64 = rawText.count == 64 && rawText.allSatisfy(\.isHexDigit)
            if isHex64 {
                return WeChatKeyBundle(passphrase: rawText, defaultRawKeyHex: rawText)
            }
            return WeChatKeyBundle(passphrase: rawText)
        }

        throw SQLCipherError.invalidHexKey("无法解析密钥文件内容")
    }

    // MARK: - Batch Decryption into Isolated Read-Only Workspace

    public struct BatchDecryptReport: Sendable {
        public let workspaceURL: URL
        public let decryptedCount: Int
        public let skippedCount: Int
        public let totalWALFramesApplied: Int
        public let details: [String]
    }

    public static func decryptAccountStorage(
        sourceStorageURL: URL,
        keyBundle: WeChatKeyBundle,
        workspaceURL: URL,
        progress: (@Sendable (String) -> Void)? = nil
    ) throws -> BatchDecryptReport {
        let fm = FileManager.default
        if fm.fileExists(atPath: workspaceURL.path) {
            try fm.removeItem(at: workspaceURL)
        }
        try fm.createDirectory(at: workspaceURL, withIntermediateDirectories: true)

        let allDBs = findDatabaseFiles(under: sourceStorageURL)
        // Prioritize essential databases for group chat export: contact, session, message
        let prioritized = allDBs.filter { url in
            let lower = url.path.lowercased()
            return lower.contains("contact") || lower.contains("session") || lower.contains("message") || lower.contains("msg_") || lower.contains("group") || lower.contains("chatroom")
        }
        let targets = prioritized.isEmpty ? allDBs : prioritized

        var decryptedCount = 0
        var skippedCount = 0
        var totalWAL = 0
        var details: [String] = []

        for dbURL in targets {
            let relPath = dbURL.path.replacingOccurrences(of: sourceStorageURL.path + "/", with: "")
            let dstURL = workspaceURL.appendingPathComponent(relPath)

            if SQLCipherDecryptor.isPlaintextSQLite(at: dbURL) {
                let stats = try SQLCipherDecryptor.decryptDatabase(
                    sourceURL: dbURL,
                    destinationURL: dstURL,
                    encKey: Data(count: 32)
                )
                decryptedCount += 1
                details.append("✓ \(relPath)（已是明文 SQLite）")
                progress?("已复制明文库：\(stats.fileName)")
                continue
            }

            do {
                let (encKey, spec) = try SQLCipherDecryptor.resolveEncKey(
                    for: dbURL,
                    relativePath: relPath,
                    bundle: keyBundle
                )
                let stats = try SQLCipherDecryptor.decryptDatabase(
                    sourceURL: dbURL,
                    destinationURL: dstURL,
                    encKey: encKey,
                    spec: spec
                )
                decryptedCount += 1
                totalWAL += stats.walFramesApplied
                let walNote = stats.walFramesApplied > 0 ? " + 合并 \(stats.walFramesApplied) 个 WAL 增量帧" : ""
                let line = "✓ \(relPath)（SQLCipher \(stats.cipherVersion)，\(stats.pagesDecrypted) 页\(walNote)）"
                details.append(line)
                progress?(line)
            } catch {
                skippedCount += 1
                let line = "⚠ 跳过 \(relPath)：\(error.localizedDescription)"
                details.append(line)
                progress?(line)
            }
        }

        if decryptedCount == 0 {
            throw SQLCipherError.keyNotFound(
                file: sourceStorageURL.lastPathComponent,
                saltHex: "所有数据库均未匹配成功，请检查密钥或口令是否正确"
            )
        }

        return BatchDecryptReport(
            workspaceURL: workspaceURL,
            decryptedCount: decryptedCount,
            skippedCount: skippedCount,
            totalWALFramesApplied: totalWAL,
            details: details
        )
    }

    // MARK: - Private Debug Copy + Zero-LLDB DYLD Interpose Key Capture (No SIP Disable, Zero Modification to Official WeChat.app)

    /// Generates an isolated helper folder containing:
    /// 1. `debug_entitlements.plist` (adds `allow-dyld-environment-variables` & `disable-library-validation` ONLY to the temporary copy)
    /// 2. `keyhook.c` (lightweight C interposer on Apple's `CCKeyDerivationPBKDF` via `__DATA,__interpose` — NO LLDB, avoids `sysctl` anti-debug exit 255)
    /// 3. `verify_keys.py` (watches hook output live, verifies every key against on-disk `.db` Page 1 HMAC-SHA512, and writes `all_keys.json`)
    /// 4. `extract_keys.sh` (checks single-instance WeChat lock, creates temp copy, compiles hook dylib, launches, verifies, and cleans up)
    public static func preparePrivateDebugCaptureScripts(
        dbStorageURL: URL?,
        outputKeyFileURL: URL
    ) throws -> (scriptURL: URL, folderURL: URL) {
        let fm = FileManager.default
        let supportDir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("WeChatGroupExporter/KeyCapture", isDirectory: true)
        try fm.createDirectory(at: supportDir, withIntermediateDirectories: true)

        let entitlementsURL = supportDir.appendingPathComponent("debug_entitlements.plist")
        let hookSourceURL = supportDir.appendingPathComponent("keyhook.c")
        let verifierScriptURL = supportDir.appendingPathComponent("verify_keys.py")
        let runnerURL = supportDir.appendingPathComponent("extract_keys.sh")

        let entitlementsXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>com.apple.security.get-task-allow</key>
            <true/>
            <key>com.apple.security.cs.allow-dyld-environment-variables</key>
            <true/>
            <key>com.apple.security.cs.disable-library-validation</key>
            <true/>
            <key>com.apple.security.cs.allow-unsigned-executable-memory</key>
            <true/>
        </dict>
        </plist>
        """
        try entitlementsXML.write(to: entitlementsURL, atomically: true, encoding: .utf8)

        let hookCSource = """
        #include <CommonCrypto/CommonCryptor.h>
        #include <CommonCrypto/CommonKeyDerivation.h>
        #include <pthread.h>
        #include <stdint.h>
        #include <stdio.h>
        #include <stdlib.h>

        static pthread_mutex_t g_log_lock = PTHREAD_MUTEX_INITIALIZER;

        static void write_hex(FILE *fp, const uint8_t *buf, size_t len) {
            for (size_t i = 0; i < len; i++) {
                fprintf(fp, "%02x", buf[i]);
            }
        }

        static int hooked_CCKeyDerivationPBKDF(
            CCPBKDFAlgorithm algorithm,
            const char *password, size_t passwordLen,
            const uint8_t *salt, size_t saltLen,
            CCPseudoRandomAlgorithm prf, uint rounds,
            uint8_t *derivedKey, size_t derivedKeyLen
        ) {
            int ret = CCKeyDerivationPBKDF(
                algorithm, password, passwordLen,
                salt, saltLen, prf, rounds,
                derivedKey, derivedKeyLen
            );
            if (ret == kCCSuccess && salt && saltLen == 16 && derivedKey && derivedKeyLen == 32) {
                if (rounds >= 64000 || (rounds == 2 && password && passwordLen == 32)) {
                    const char *logPath = getenv("WECHAT_HOOK_LOG");
                    if (logPath && logPath[0] != '\\0') {
                        pthread_mutex_lock(&g_log_lock);
                        FILE *fp = fopen(logPath, "a");
                        if (fp) {
                            fprintf(fp, "{\\"rounds\\":%u,\\"prf\\":%u,\\"salt\\":\\"", rounds, (unsigned)prf);
                            write_hex(fp, salt, saltLen);
                            fprintf(fp, "\\",\\"dk\\":\\"");
                            write_hex(fp, derivedKey, derivedKeyLen);
                            fprintf(fp, "\\",\\"pw\\":\\"");
                            if (password && passwordLen > 0 && passwordLen <= 256) {
                                write_hex(fp, (const uint8_t *)password, passwordLen);
                            }
                            fprintf(fp, "\\"}\\n");
                            fclose(fp);
                        }
                        pthread_mutex_unlock(&g_log_lock);
                    }
                }
            }
            return ret;
        }

        __attribute__((used, section("__DATA,__interpose")))
        static struct { const void *replacement; const void *replacee; } interposers[] = {
            { (const void *)hooked_CCKeyDerivationPBKDF, (const void *)CCKeyDerivationPBKDF }
        };
        """
        try hookCSource.write(to: hookSourceURL, atomically: true, encoding: .utf8)

        let dbStoragePath = dbStorageURL?.path ?? ""
        let verifierPython = """
        #!/usr/bin/env python3
        # Watches WECHAT_HOOK_LOG written by libkeyhook.dylib, verifies every captured key
        # against on-disk SQLCipher 4/3 database Page 1 HMAC, and writes verified all_keys.json.

        import glob
        import hashlib
        import hmac
        import json
        import os
        import struct
        import sys
        import time

        DB_STORAGE = os.environ.get("WECHAT_DB_STORAGE", \(jsonQuoted(dbStoragePath)))
        OUT_FILE = os.environ.get("WECHAT_KEY_OUTPUT", \(jsonQuoted(outputKeyFileURL.path)))
        HOOK_LOG = os.environ.get("WECHAT_HOOK_LOG", "")

        def auto_find_db_storage():
            if DB_STORAGE and os.path.isdir(DB_STORAGE):
                return DB_STORAGE
            home = os.path.expanduser("~")
            patterns = [
                os.path.join(home, "Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files/*/db_storage"),
                os.path.join(home, "Library/Containers/com.tencent.xinWeChat/Data/Documents/app_data/xwechat_files/*/db_storage"),
            ]
            for pat in patterns:
                matches = sorted(glob.glob(pat))
                if matches:
                    return matches[0]
            return ""

        def scan_disk_dbs(root_dir):
            dbs = {}
            if not root_dir or not os.path.isdir(root_dir):
                return dbs
            for root, _, files in os.walk(root_dir):
                for name in files:
                    if not name.endswith(".db"):
                        continue
                    full = os.path.join(root, name)
                    rel = os.path.relpath(full, root_dir)
                    try:
                        with open(full, "rb") as f:
                            page1 = f.read(4096)
                        if len(page1) == 4096 and not page1.startswith(b"SQLite format 3\\x00"):
                            dbs[rel] = (page1[:16].hex(), page1)
                    except Exception:
                        pass
            return dbs

        def verify_sqlcipher4(enc_key_bytes, page1):
            salt = page1[:16]
            mac_salt = bytes(b ^ 0x3a for b in salt)
            mac_key = hashlib.pbkdf2_hmac("sha512", enc_key_bytes, mac_salt, 2, dklen=32)
            expected = hmac.new(mac_key, page1[16:4032] + struct.pack("<I", 1), hashlib.sha512).digest()
            return hmac.compare_digest(expected, page1[4032:4096])

        def save_bundle(captured_keys, passphrases):
            payload = {
                "cipher_version": 4,
                "keys": captured_keys,
            }
            if passphrases:
                payload["passphrase"] = next(iter(passphrases))
            os.makedirs(os.path.dirname(OUT_FILE), exist_ok=True)
            with open(OUT_FILE, "w", encoding="utf-8") as f:
                json.dump(payload, f, indent=2, ensure_ascii=False)

        def main():
            storage = auto_find_db_storage()
            disk_dbs = scan_disk_dbs(storage)
            print(f"[验真器] 监控数据目录: {storage or '(未检测到，请确认终端已授完全磁盘访问权限)'}", flush=True)
            print(f"[验真器] 发现 {len(disk_dbs)} 个加密 .db 文件，等待微信打开数据库...", flush=True)

            captured_keys = {}
            passphrases = set()
            seen_lines = 0
            tested_keys = set()

            while True:
                if HOOK_LOG and os.path.isfile(HOOK_LOG):
                    try:
                        with open(HOOK_LOG, "r", encoding="utf-8") as f:
                            lines = f.readlines()
                    except Exception:
                        lines = []

                    if len(lines) > seen_lines:
                        if not disk_dbs:
                            storage = auto_find_db_storage()
                            disk_dbs = scan_disk_dbs(storage)

                        new_lines = lines[seen_lines:]
                        seen_lines = len(lines)
                        changed = False

                        for line in new_lines:
                            line = line.strip()
                            if not line:
                                continue
                            try:
                                rec = json.loads(line)
                            except Exception:
                                continue

                            rounds = rec.get("rounds", 0)
                            salt_hex = rec.get("salt", "")
                            dk_hex = rec.get("dk", "")
                            pw_hex = rec.get("pw", "")

                            candidates = []
                            if rounds >= 64000 and len(dk_hex) == 64:
                                candidates.append((bytes.fromhex(dk_hex), salt_hex))
                                if pw_hex:
                                    try:
                                        pw_bytes = bytes.fromhex(pw_hex)
                                        try:
                                            passphrases.add(pw_bytes.decode("utf-8"))
                                        except Exception:
                                            passphrases.add(pw_hex)
                                    except Exception:
                                        pass
                            elif rounds == 2 and len(pw_hex) == 64:
                                # SQLCipher MAC key derivation: password IS the 32-byte enc_key, salt = db_salt XOR 0x3a
                                orig_salt = bytes(b ^ 0x3a for b in bytes.fromhex(salt_hex)).hex()
                                candidates.append((bytes.fromhex(pw_hex), orig_salt))

                            for key_bytes, hint_salt in candidates:
                                khex = key_bytes.hex()
                                if khex in tested_keys:
                                    continue
                                tested_keys.add(khex)

                                if disk_dbs:
                                    for rel, (db_salt, page1) in disk_dbs.items():
                                        if rel in captured_keys:
                                            continue
                                        if verify_sqlcipher4(key_bytes, page1):
                                            captured_keys[rel] = {"enc_key": khex, "salt": db_salt}
                                            print(f"[验真器] ✓ 验真命中 ({len(captured_keys)}/{len(disk_dbs)}): {rel}", flush=True)
                                            changed = True
                                else:
                                    # Even if disk_dbs wasn't readable due to FDA, still record raw salt->key mapping!
                                    captured_keys[hint_salt] = {"enc_key": khex, "salt": hint_salt}
                                    print(f"[验真器] ✓ 捕获密钥 (salt={hint_salt[:12]}...)", flush=True)
                                    changed = True

                        if changed:
                            save_bundle(captured_keys, passphrases)
                            essential = [k for k in captured_keys if ("contact" in k or "message_" in k)]
                            if len(essential) >= 2:
                                print(f"[验真器] ★ 已获取核心联系人与消息库密钥，已保存至: {OUT_FILE}", flush=True)
                                print("[验真器]   你可以多点开几个群聊确保全部消息分片被打开，然后关闭此微信窗口或按 Ctrl+C 结束。", flush=True)

                time.sleep(0.3)

        if __name__ == "__main__":
            try:
                main()
            except KeyboardInterrupt:
                sys.exit(0)
        """
        try verifierPython.write(to: verifierScriptURL, atomically: true, encoding: .utf8)

        let runnerShell = """
        #!/bin/zsh
        set -euo pipefail

        echo "=============================================================="
        echo "  WeChatGroupExporter 私有调试副本安全提密向导 (免 LLDB 版)"
        echo "  - 适配微信 4.1 / 4.2 (arm64)，绕开 LLDB 反调试退出 255"
        echo "  - 绝不修改官方 /Applications/WeChat.app，无需关闭 SIP"
        echo "  - 提取完成后自动清理临时副本"
        echo "=============================================================="

        # 0. Check single-instance WeChat lock (main cause of immediate exit 255!)
        if pgrep -x "WeChat" >/dev/null 2>&1; then
          echo ""
          echo "[检测] 发现原版微信正在运行！Mac 微信有单例互斥锁，不退出原版会导致临时副本启动即退出(255)。"
          printf "是否先自动退出当前正在运行的微信？[Y/n] "
          read -r REPLY
          if [[ -z "$REPLY" || "$REPLY" == [Yy]* ]]; then
            osascript -e 'tell application "WeChat" to quit' 2>/dev/null || killall WeChat 2>/dev/null || true
            sleep 2
            if pgrep -x "WeChat" >/dev/null 2>&1; then
              killall -TERM WeChat 2>/dev/null || true
              sleep 1
            fi
            echo "[检测] ✓ 原版微信已退出。"
          else
            echo "[取消] 请先手动完全退出微信 (Cmd+Q) 后再重新运行此脚本。"
            exit 0
          fi
        fi

        TMP_DIR="$(mktemp -d /tmp/WeChatDebugCopy.XXXXXX)"
        DEBUG_APP="$TMP_DIR/WeChat.app"
        HOOK_DYLIB="$TMP_DIR/libkeyhook.dylib"
        export WECHAT_HOOK_LOG="$TMP_DIR/hook_capture.jsonl"
        export WECHAT_DB_STORAGE=\(shellQuoted(dbStoragePath))
        export WECHAT_KEY_OUTPUT=\(shellQuoted(outputKeyFileURL.path))
        ENTITLEMENTS=\(shellQuoted(entitlementsURL.path))
        HOOK_SRC=\(shellQuoted(hookSourceURL.path))
        VERIFIER=\(shellQuoted(verifierScriptURL.path))
        VERIFIER_PID=""

        cleanup() {
          echo ""
          if [[ -n "$VERIFIER_PID" ]]; then
            kill "$VERIFIER_PID" 2>/dev/null || true
          fi
          echo "[清理] 正在移除临时调试副本: $TMP_DIR"
          rm -rf "$TMP_DIR" || true
        }
        trap cleanup EXIT

        echo "[1/4] 正在复制 /Applications/WeChat.app 到临时隔离目录（原版零改动）..."
        ditto /Applications/WeChat.app "$DEBUG_APP"

        echo "[2/4] 正在编译轻量级 CCKeyDerivationPBKDF 拦截库并对临时副本做 Ad-hoc 签名..."
        clang -dynamiclib -O2 "$HOOK_SRC" -o "$HOOK_DYLIB"
        codesign --force --sign - "$HOOK_DYLIB"
        xattr -cr "$DEBUG_APP" 2>/dev/null || true
        codesign --force --deep --sign - --entitlements "$ENTITLEMENTS" "$DEBUG_APP"

        echo "[3/4] 正在启动后台密钥验真器，并拉起临时微信副本（无调试器附加）..."
        echo ">>> 请在弹出的微信窗口中点击登录，登录进入主界面并点开你想导出的群聊；"
        echo ">>> 看到下方提示「★ 已获取核心联系人与消息库密钥」后，退出该临时微信窗口即可！"
        python3 "$VERIFIER" &
        VERIFIER_PID=$!

        set +e
        DYLD_INSERT_LIBRARIES="$HOOK_DYLIB" "$DEBUG_APP/Contents/MacOS/WeChat"
        WX_STATUS=$?
        set -e

        sleep 1

        if [[ -f "$WECHAT_KEY_OUTPUT" ]]; then
          echo ""
          echo "[4/4] ✓ 成功生成已验真密钥文件: $WECHAT_KEY_OUTPUT"
          echo "现在可以回到 WeChatGroupExporter 应用点击「一键解密并加载群聊」。"
        else
          echo ""
          echo "[提示] 微信副本退出码: $WX_STATUS，尚未生成密钥文件。"
          echo "排查建议："
          echo "  1) 请确认系统菜单栏/程序坞中没有残留原版微信进程（彻底 Cmd+Q）；"
          echo "  2) 请确认终端已授予「系统设置 -> 隐私与安全性 -> 完全磁盘访问权限」；"
          echo "  3) 若终端提示安全拦截，请在「隐私与安全性」允许运行，或将终端完整输出反馈排查。"
        fi
        """
        try runnerShell.write(to: runnerURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: runnerURL.path)

        return (runnerURL, supportDir)
    }

    private static func jsonQuoted(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    private static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
