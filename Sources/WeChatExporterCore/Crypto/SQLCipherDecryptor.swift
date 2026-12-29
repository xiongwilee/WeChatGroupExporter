import CommonCrypto
import Foundation

public enum SQLCipherError: LocalizedError, Sendable {
    case fileTooSmall(String)
    case invalidHexKey(String)
    case hmacVerificationFailed(file: String, page: UInt32)
    case cryptoFailure(status: Int32)
    case keyNotFound(file: String, saltHex: String)
    case unsupportedWALFormat(String)

    public var errorDescription: String? {
        switch self {
        case .fileTooSmall(let path):
            return "数据库文件过小或为空：\(path)"
        case .invalidHexKey(let msg):
            return "密钥格式无效：\(msg)"
        case .hmacVerificationFailed(let file, let page):
            return "密钥校验失败（HMAC 不匹配）：\(file) 第 \(page) 页"
        case .cryptoFailure(let status):
            return "CommonCrypto 加解密失败，状态码：\(status)"
        case .keyNotFound(let file, let saltHex):
            return "未找到 \(file) 对应的解密密钥（Salt: \(saltHex)）"
        case .unsupportedWALFormat(let msg):
            return "不支持的 WAL 文件格式：\(msg)"
        }
    }
}

public struct SQLCipherSpec: Sendable {
    public let version: Int
    public let pageSize: Int
    public let saltSize: Int
    public let ivSize: Int
    public let hmacSize: Int
    public let reserveSize: Int
    public let kdfIterations: UInt32
    public let useSHA512: Bool

    public static let v4 = SQLCipherSpec(
        version: 4,
        pageSize: 4096,
        saltSize: 16,
        ivSize: 16,
        hmacSize: 64,
        reserveSize: 80,
        kdfIterations: 256_000,
        useSHA512: true
    )

    public static let v3Page1024 = SQLCipherSpec(
        version: 3,
        pageSize: 1024,
        saltSize: 16,
        ivSize: 16,
        hmacSize: 20,
        reserveSize: 48,
        kdfIterations: 64_000,
        useSHA512: false
    )

    public static let v3Page4096 = SQLCipherSpec(
        version: 3,
        pageSize: 4096,
        saltSize: 16,
        ivSize: 16,
        hmacSize: 20,
        reserveSize: 48,
        kdfIterations: 64_000,
        useSHA512: false
    )
}

public struct SQLCipherDecryptionStats: Sendable {
    public let fileName: String
    public let pagesDecrypted: Int
    public let walFramesApplied: Int
    public let alreadyPlaintext: Bool
    public let cipherVersion: Int
}

public enum SQLCipherDecryptor {
    public static let sqliteHeader = Data("SQLite format 3\0".utf8)

    // MARK: - Utilities

    public static func isPlaintextSQLite(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 16) else { return false }
        return header == sqliteHeader
    }

    public static func readSalt(at url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: 16), data.count == 16 else {
            throw SQLCipherError.fileTooSmall(url.lastPathComponent)
        }
        return data
    }

    public static func hexString(from data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    public static func data(fromHex hex: String) throws -> Data {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("x'") && cleaned.hasSuffix("'") {
            cleaned = String(cleaned.dropFirst(2).dropLast())
        } else if cleaned.hasPrefix("0x") || cleaned.hasPrefix("0X") {
            cleaned = String(cleaned.dropFirst(2))
        }
        guard cleaned.count % 2 == 0, !cleaned.isEmpty else {
            throw SQLCipherError.invalidHexKey("Hex 长度必须为偶数")
        }
        var bytes = Data(capacity: cleaned.count / 2)
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let nextIndex = cleaned.index(index, offsetBy: 2)
            guard let byte = UInt8(cleaned[index..<nextIndex], radix: 16) else {
                throw SQLCipherError.invalidHexKey("包含非法十六进制字符")
            }
            bytes.append(byte)
            index = nextIndex
        }
        return bytes
    }

    // MARK: - Key Derivation (PBKDF2 via CommonCrypto)

    public static func deriveKey(
        passphrase: Data,
        salt: Data,
        iterations: UInt32,
        useSHA512: Bool,
        keyLength: Int = 32
    ) throws -> Data {
        var derived = Data(count: keyLength)
        let prf: CCPseudoRandomAlgorithm = useSHA512
            ? CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512)
            : CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1)

        let status = derived.withUnsafeMutableBytes { derivedPtr in
            passphrase.withUnsafeBytes { passPtr in
                salt.withUnsafeBytes { saltPtr in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passPtr.bindMemory(to: Int8.self).baseAddress,
                        passphrase.count,
                        saltPtr.bindMemory(to: UInt8.self).baseAddress,
                        salt.count,
                        prf,
                        iterations,
                        derivedPtr.bindMemory(to: UInt8.self).baseAddress,
                        keyLength
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw SQLCipherError.cryptoFailure(status: status)
        }
        return derived
    }

    public static func deriveMacKey(encKey: Data, salt: Data, useSHA512: Bool) throws -> Data {
        let macSalt = Data(salt.map { $0 ^ 0x3a })
        return try deriveKey(
            passphrase: encKey,
            salt: macSalt,
            iterations: 2,
            useSHA512: useSHA512,
            keyLength: 32
        )
    }

    // MARK: - HMAC & AES-256-CBC

    public static func computePageHMAC(
        page: Data,
        pageNumber: UInt32,
        macKey: Data,
        spec: SQLCipherSpec
    ) -> Data {
        let startOffset = (pageNumber == 1) ? spec.saltSize : 0
        let hmacInputEnd = spec.pageSize - spec.reserveSize + spec.ivSize
        let alg: CCHmacAlgorithm = spec.useSHA512
            ? CCHmacAlgorithm(kCCHmacAlgSHA512)
            : CCHmacAlgorithm(kCCHmacAlgSHA1)

        var ctx = CCHmacContext()
        macKey.withUnsafeBytes { keyPtr in
            CCHmacInit(&ctx, alg, keyPtr.baseAddress, macKey.count)
        }

        page.withUnsafeBytes { pagePtr in
            let base = pagePtr.baseAddress!.advanced(by: startOffset)
            CCHmacUpdate(&ctx, base, hmacInputEnd - startOffset)
        }

        var pgnoLE = pageNumber.littleEndian
        withUnsafeBytes(of: &pgnoLE) { pgnoPtr in
            CCHmacUpdate(&ctx, pgnoPtr.baseAddress, 4)
        }

        var out = Data(count: spec.hmacSize)
        out.withUnsafeMutableBytes { outPtr in
            CCHmacFinal(&ctx, outPtr.baseAddress)
        }
        return out
    }

    public static func verifyPageHMAC(
        page: Data,
        pageNumber: UInt32,
        macKey: Data,
        spec: SQLCipherSpec
    ) -> Bool {
        guard page.count == spec.pageSize else { return false }
        let expected = computePageHMAC(page: page, pageNumber: pageNumber, macKey: macKey, spec: spec)
        let hmacStart = spec.pageSize - spec.reserveSize + spec.ivSize
        let actual = page.subdata(in: hmacStart..<(hmacStart + spec.hmacSize))
        return constantTimeEqual(expected, actual)
    }

    private static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }

    public static func aes256CBC(
        operation: CCOperation,
        input: Data,
        key: Data,
        iv: Data
    ) throws -> Data {
        let outputCapacity = input.count
        var output = Data(count: outputCapacity)
        var outLength = 0
        let status = output.withUnsafeMutableBytes { outPtr in
            input.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(
                            operation,
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(0), // No padding: SQLCipher pages are exact 16-byte multiples
                            keyPtr.baseAddress,
                            kCCKeySizeAES256,
                            ivPtr.baseAddress,
                            inPtr.baseAddress,
                            input.count,
                            outPtr.baseAddress,
                            outputCapacity,
                            &outLength
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess, outLength == input.count else {
            throw SQLCipherError.cryptoFailure(status: status)
        }
        return output
    }

    public static func decryptPage(
        encryptedPage: Data,
        pageNumber: UInt32,
        encKey: Data,
        macKey: Data,
        spec: SQLCipherSpec,
        verifyHMAC: Bool = true
    ) throws -> Data {
        if verifyHMAC && !verifyPageHMAC(page: encryptedPage, pageNumber: pageNumber, macKey: macKey, spec: spec) {
            throw SQLCipherError.hmacVerificationFailed(file: "page", page: pageNumber)
        }

        let ivStart = spec.pageSize - spec.reserveSize
        let iv = encryptedPage.subdata(in: ivStart..<(ivStart + spec.ivSize))
        let startOffset = (pageNumber == 1) ? spec.saltSize : 0
        let ciphertext = encryptedPage.subdata(in: startOffset..<ivStart)
        let plaintext = try aes256CBC(operation: CCOperation(kCCDecrypt), input: ciphertext, key: encKey, iv: iv)

        var page = Data(capacity: spec.pageSize)
        if pageNumber == 1 {
            page.append(sqliteHeader)
        }
        page.append(plaintext)
        page.append(Data(count: spec.reserveSize))
        return page
    }

    // MARK: - Key Resolution & Verification

    public static func resolveEncKey(
        for dbURL: URL,
        relativePath: String,
        bundle: WeChatKeyBundle
    ) throws -> (encKey: Data, spec: SQLCipherSpec) {
        let salt = try readSalt(at: dbURL)
        let saltHex = hexString(from: salt)
        let fileName = dbURL.lastPathComponent

        let candidateSpecs: [SQLCipherSpec] = bundle.cipherVersion == 3
            ? [.v3Page1024, .v3Page4096, .v4]
            : [.v4, .v3Page1024, .v3Page4096]

        let page1Data = try readPage(at: dbURL, pageSize: 4096)

        // Helper to test raw key hex (64 hex chars = 32B encKey, or 96 hex chars = 32B encKey + 16B salt)
        func testRawKeyHex(_ hex: String) -> (Data, SQLCipherSpec)? {
            guard let raw = try? data(fromHex: hex), raw.count >= 32 else { return nil }
            let key32 = raw.prefix(32)
            for spec in candidateSpecs {
                guard page1Data.count >= spec.pageSize else { continue }
                let page = page1Data.prefix(spec.pageSize)
                if let macKey = try? deriveMacKey(encKey: key32, salt: salt, useSHA512: spec.useSHA512),
                   verifyPageHMAC(page: Data(page), pageNumber: 1, macKey: macKey, spec: spec) {
                    return (Data(key32), spec)
                }
            }
            return nil
        }

        // 1. Lookup by relativePath, filename, or saltHex in bundle.keys
        let lookupKeys = [
            relativePath,
            fileName,
            saltHex,
            relativePath.lowercased(),
            fileName.lowercased()
        ]
        for lookup in lookupKeys {
            if let entry = bundle.keys[lookup], let matched = testRawKeyHex(entry.encKeyHex) {
                return matched
            }
        }

        // 2. Match by saltHex across all entries
        for entry in bundle.keys.values {
            if entry.saltHex?.lowercased() == saltHex, let matched = testRawKeyHex(entry.encKeyHex) {
                return matched
            }
        }

        // 3. Try every unique raw key in bundle (fast: only 2 PBKDF2 iterations for MAC key!)
        var testedHex = Set<String>()
        if let defaultKey = bundle.defaultRawKeyHex, !defaultKey.isEmpty {
            testedHex.insert(defaultKey.lowercased())
            if let matched = testRawKeyHex(defaultKey) {
                return matched
            }
        }
        for entry in bundle.keys.values {
            let lower = entry.encKeyHex.lowercased()
            if testedHex.insert(lower).inserted, let matched = testRawKeyHex(lower) {
                return matched
            }
        }

        // 4. Derive from master passphrase (WeChat 4.1+/4.2 passphrase model!)
        if let passphrase = bundle.passphrase, !passphrase.isEmpty {
            let passphraseCandidates: [Data] = {
                var list: [Data] = [Data(passphrase.utf8)]
                if let rawPass = try? data(fromHex: passphrase) {
                    list.append(rawPass)
                }
                return list
            }()
            for passData in passphraseCandidates {
                for spec in candidateSpecs {
                    guard page1Data.count >= spec.pageSize else { continue }
                    let page = page1Data.prefix(spec.pageSize)
                    if let derived = try? deriveKey(
                        passphrase: passData,
                        salt: salt,
                        iterations: spec.kdfIterations,
                        useSHA512: spec.useSHA512,
                        keyLength: 32
                    ),
                       let macKey = try? deriveMacKey(encKey: derived, salt: salt, useSHA512: spec.useSHA512),
                       verifyPageHMAC(page: Data(page), pageNumber: 1, macKey: macKey, spec: spec) {
                        return (derived, spec)
                    }
                }
            }
        }

        throw SQLCipherError.keyNotFound(file: relativePath, saltHex: saltHex)
    }

    private static func readPage(at url: URL, pageSize: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: pageSize), data.count >= 1024 else {
            throw SQLCipherError.fileTooSmall(url.lastPathComponent)
        }
        return data
    }

    // MARK: - Full Database + WAL Decryption

    public static func decryptDatabase(
        sourceURL: URL,
        destinationURL: URL,
        encKey: Data,
        spec: SQLCipherSpec = .v4
    ) throws -> SQLCipherDecryptionStats {
        let fm = FileManager.default
        try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }

        // If already plaintext SQLite, just copy (plus WAL/SHM if present)
        if isPlaintextSQLite(at: sourceURL) {
            try fm.copyItem(at: sourceURL, to: destinationURL)
            for suffix in ["-wal", "-shm"] {
                let sidecarSrc = URL(fileURLWithPath: sourceURL.path + suffix)
                let sidecarDst = URL(fileURLWithPath: destinationURL.path + suffix)
                if fm.fileExists(atPath: sidecarSrc.path) {
                    try? fm.removeItem(at: sidecarDst)
                    try? fm.copyItem(at: sidecarSrc, to: sidecarDst)
                }
            }
            return SQLCipherDecryptionStats(
                fileName: sourceURL.lastPathComponent,
                pagesDecrypted: 0,
                walFramesApplied: 0,
                alreadyPlaintext: true,
                cipherVersion: 0
            )
        }

        let attrs = try fm.attributesOfItem(atPath: sourceURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.intValue ?? 0
        guard fileSize >= spec.pageSize else {
            throw SQLCipherError.fileTooSmall(sourceURL.lastPathComponent)
        }

        let totalPages = fileSize / spec.pageSize
        let inHandle = try FileHandle(forReadingFrom: sourceURL)
        defer { try? inHandle.close() }

        guard let firstPage = try inHandle.read(upToCount: spec.pageSize), firstPage.count == spec.pageSize else {
            throw SQLCipherError.fileTooSmall(sourceURL.lastPathComponent)
        }
        let salt = firstPage.subdata(in: 0..<spec.saltSize)
        let macKey = try deriveMacKey(encKey: encKey, salt: salt, useSHA512: spec.useSHA512)

        fm.createFile(atPath: destinationURL.path, contents: nil)
        let outHandle = try FileHandle(forUpdating: destinationURL)
        defer { try? outHandle.close() }

        // Decrypt Page 1 (with strict HMAC verification)
        let decryptedPage1 = try decryptPage(
            encryptedPage: firstPage,
            pageNumber: 1,
            encKey: encKey,
            macKey: macKey,
            spec: spec,
            verifyHMAC: true
        )
        try outHandle.write(contentsOf: decryptedPage1)

        // Decrypt remaining pages
        var pagesDecrypted = 1
        for pgno in 2...max(2, totalPages) where pgno <= totalPages {
            guard let pageData = try inHandle.read(upToCount: spec.pageSize), pageData.count == spec.pageSize else {
                break
            }
            let decrypted = try decryptPage(
                encryptedPage: pageData,
                pageNumber: UInt32(pgno),
                encKey: encKey,
                macKey: macKey,
                spec: spec,
                verifyHMAC: true
            )
            try outHandle.write(contentsOf: decrypted)
            pagesDecrypted += 1
        }

        // Apply encrypted WAL frames if a .db-wal file exists alongside sourceURL
        let walURL = URL(fileURLWithPath: sourceURL.path + "-wal")
        var walFramesApplied = 0
        var overlaidPages = Set<UInt32>()
        if fm.fileExists(atPath: walURL.path) {
            walFramesApplied = try applyEncryptedWAL(
                walURL: walURL,
                toPlaintextHandle: outHandle,
                encKey: encKey,
                macKey: macKey,
                spec: spec,
                overlaidPages: &overlaidPages
            )
        }

        // Normalize SQLite header bytes 18-19 from WAL mode (2,2) to rollback mode (1,1)
        // so SQLite opens the decrypted standalone DB cleanly without needing -wal/-shm sidecars.
        try normalizeJournalModeHeader(handle: outHandle)

        return SQLCipherDecryptionStats(
            fileName: sourceURL.lastPathComponent,
            pagesDecrypted: pagesDecrypted,
            walFramesApplied: walFramesApplied,
            alreadyPlaintext: false,
            cipherVersion: spec.version
        )
    }

    /// Decrypts committed SQLCipher WAL frames and patches them directly into the plaintext SQLite file.
    static func applyEncryptedWAL(
        walURL: URL,
        toPlaintextHandle outHandle: FileHandle,
        encKey: Data,
        macKey: Data,
        spec: SQLCipherSpec,
        overlaidPages: inout Set<UInt32>
    ) throws -> Int {
        let walData = try Data(contentsOf: walURL)
        guard walData.count >= 32 else { return 0 }

        let magic = walData.readUInt32BE(at: 0)
        guard magic == 0x377f0682 || magic == 0x377f0683 else {
            return 0 // Empty or uninitialized WAL
        }
        let walPageSize = Int(walData.readUInt32BE(at: 8))
        guard walPageSize == spec.pageSize else {
            throw SQLCipherError.unsupportedWALFormat("WAL 页大小 \(walPageSize) 与数据库页大小 \(spec.pageSize) 不一致")
        }

        let walSalt1 = walData.readUInt32BE(at: 16)
        let walSalt2 = walData.readUInt32BE(at: 20)

        let frameHeaderSize = 24
        let frameSize = frameHeaderSize + spec.pageSize
        var offset = 32
        var pendingFrames: [(pgno: UInt32, decryptedPage: Data)] = []
        var totalApplied = 0

        while offset + frameSize <= walData.count {
            let pgno = walData.readUInt32BE(at: offset)
            let dbSizeAfterCommit = walData.readUInt32BE(at: offset + 4)
            let frameSalt1 = walData.readUInt32BE(at: offset + 8)
            let frameSalt2 = walData.readUInt32BE(at: offset + 12)

            // Stop at the first frame whose salt doesn't match the active WAL header cycle
            if frameSalt1 != walSalt1 || frameSalt2 != walSalt2 || pgno == 0 {
                break
            }

            let encryptedFramePage = walData.subdata(in: (offset + frameHeaderSize)..<(offset + frameSize))

            // Decrypt the WAL frame page
            let decryptedPage: Data
            if pgno == 1 {
                // Page 1 in SQLCipher WAL retains the 16-byte salt prefix at offset 0..<16
                if verifyPageHMAC(page: encryptedFramePage, pageNumber: 1, macKey: macKey, spec: spec) {
                    decryptedPage = try decryptPage(
                        encryptedPage: encryptedFramePage,
                        pageNumber: 1,
                        encKey: encKey,
                        macKey: macKey,
                        spec: spec,
                        verifyHMAC: true
                    )
                } else {
                    // Fallback: some builds omit salt prefix on WAL page 1
                    let ivStart = spec.pageSize - spec.reserveSize
                    let iv = encryptedFramePage.subdata(in: ivStart..<(ivStart + spec.ivSize))
                    let cipher = encryptedFramePage.subdata(in: 0..<ivStart)
                    var plain = try aes256CBC(operation: CCOperation(kCCDecrypt), input: cipher, key: encKey, iv: iv)
                    if plain.prefix(16) == sqliteHeader {
                        plain.append(Data(count: spec.reserveSize))
                        decryptedPage = plain
                    } else {
                        break
                    }
                }
            } else {
                guard verifyPageHMAC(page: encryptedFramePage, pageNumber: pgno, macKey: macKey, spec: spec) else {
                    break
                }
                decryptedPage = try decryptPage(
                    encryptedPage: encryptedFramePage,
                    pageNumber: pgno,
                    encKey: encKey,
                    macKey: macKey,
                    spec: spec,
                    verifyHMAC: true
                )
            }

            pendingFrames.append((pgno: pgno, decryptedPage: decryptedPage))

            // Commit boundary: flush all buffered frames of this transaction into the plaintext DB
            if dbSizeAfterCommit > 0 {
                for frame in pendingFrames {
                    let fileOffset = UInt64(frame.pgno - 1) * UInt64(spec.pageSize)
                    try outHandle.seek(toOffset: fileOffset)
                    try outHandle.write(contentsOf: frame.decryptedPage)
                    overlaidPages.insert(frame.pgno)
                    totalApplied += 1
                }
                let expectedLength = UInt64(dbSizeAfterCommit) * UInt64(spec.pageSize)
                try outHandle.truncate(atOffset: expectedLength)
                pendingFrames.removeAll(keepingCapacity: true)
            }

            offset += frameSize
        }

        return totalApplied
    }

    static func normalizeJournalModeHeader(handle: FileHandle) throws {
        try handle.seek(toOffset: 18)
        guard let modeBytes = try handle.read(upToCount: 2), modeBytes.count == 2 else { return }
        if modeBytes[0] == 2 || modeBytes[1] == 2 {
            try handle.seek(toOffset: 18)
            try handle.write(contentsOf: Data([1, 1]))
        }
    }

    // MARK: - Test Helper: SQLCipher 4 Page & WAL Encryptor (for self-tests & demo generation)

    public static func encryptDatabaseForTesting(
        plaintextURL: URL,
        encryptedURL: URL,
        passphrase: Data,
        salt: Data,
        spec: SQLCipherSpec = .v4
    ) throws -> (encKey: Data, macKey: Data) {
        let encKey = try deriveKey(
            passphrase: passphrase,
            salt: salt,
            iterations: spec.kdfIterations,
            useSHA512: spec.useSHA512,
            keyLength: 32
        )
        let macKey = try deriveMacKey(encKey: encKey, salt: salt, useSHA512: spec.useSHA512)

        let plainData = try Data(contentsOf: plaintextURL)
        let pageCount = plainData.count / spec.pageSize
        var output = Data(capacity: plainData.count)

        for index in 0..<pageCount {
            let pgno = UInt32(index + 1)
            let page = plainData.subdata(in: (index * spec.pageSize)..<((index + 1) * spec.pageSize))
            let encrypted = try encryptPageForTesting(
                plaintextPage: page,
                pageNumber: pgno,
                encKey: encKey,
                macKey: macKey,
                salt: salt,
                spec: spec
            )
            output.append(encrypted)
        }
        try FileManager.default.createDirectory(
            at: encryptedURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try output.write(to: encryptedURL)
        return (encKey, macKey)
    }

    public static func encryptPageForTesting(
        plaintextPage: Data,
        pageNumber: UInt32,
        encKey: Data,
        macKey: Data,
        salt: Data,
        spec: SQLCipherSpec = .v4
    ) throws -> Data {
        var iv = Data(count: spec.ivSize)
        for i in 0..<spec.ivSize {
            iv[i] = UInt8((Int(pageNumber) * 31 + i * 17) & 0xff)
        }

        let startOffset = (pageNumber == 1) ? spec.saltSize : 0
        let ivStart = spec.pageSize - spec.reserveSize
        let plainSlice = plaintextPage.subdata(in: startOffset..<ivStart)
        let cipherSlice = try aes256CBC(operation: CCOperation(kCCEncrypt), input: plainSlice, key: encKey, iv: iv)

        var encryptedPage = Data(capacity: spec.pageSize)
        if pageNumber == 1 {
            encryptedPage.append(salt)
        }
        encryptedPage.append(cipherSlice)
        encryptedPage.append(iv)
        encryptedPage.append(Data(count: spec.reserveSize - spec.ivSize))

        let hmac = computePageHMAC(page: encryptedPage, pageNumber: pageNumber, macKey: macKey, spec: spec)
        let hmacRange = (ivStart + spec.ivSize)..<(ivStart + spec.ivSize + spec.hmacSize)
        encryptedPage.replaceSubrange(hmacRange, with: hmac)
        return encryptedPage
    }
}

private extension Data {
    func readUInt32BE(at offset: Int) -> UInt32 {
        let b0 = UInt32(self[offset]) << 24
        let b1 = UInt32(self[offset + 1]) << 16
        let b2 = UInt32(self[offset + 2]) << 8
        let b3 = UInt32(self[offset + 3])
        return b0 | b1 | b2 | b3
    }
}
