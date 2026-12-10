import Darwin
import Foundation

public enum ZstdError: LocalizedError, Sendable {
    case libraryUnavailable
    case decompressionFailed(String)
    case compressionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .libraryUnavailable:
            return "未找到 libzstd 动态库或 zstd 命令行工具，无法解压 WCDB 压缩消息"
        case .decompressionFailed(let msg):
            return "Zstd 解压失败：\(msg)"
        case .compressionFailed(let msg):
            return "Zstd 压缩失败：\(msg)"
        }
    }
}

/// Native libzstd wrapper loaded dynamically via dlopen (prefers embedded Frameworks/libzstd,
/// falls back to Homebrew/system libzstd or zstd CLI) so the Swift package builds cleanly everywhere.
public final class ZstdDecompressor: @unchecked Sendable {
    public static let shared = ZstdDecompressor()

    private typealias FnGetFrameContentSize = @convention(c) (UnsafeRawPointer, Int) -> UInt64
    private typealias FnDecompress = @convention(c) (UnsafeMutableRawPointer, Int, UnsafeRawPointer, Int) -> Int
    private typealias FnCompress = @convention(c) (UnsafeMutableRawPointer, Int, UnsafeRawPointer, Int, Int32) -> Int
    private typealias FnCompressBound = @convention(c) (Int) -> Int
    private typealias FnIsError = @convention(c) (Int) -> UInt32
    private typealias FnGetErrorName = @convention(c) (Int) -> UnsafePointer<CChar>
    private typealias FnCreateDStream = @convention(c) () -> UnsafeMutableRawPointer?
    private typealias FnFreeDStream = @convention(c) (UnsafeMutableRawPointer?) -> Int
    private typealias FnDecompressStream = @convention(c) (
        UnsafeMutableRawPointer?,
        UnsafeMutableRawPointer?,
        UnsafeMutableRawPointer?
    ) -> Int

    private struct ZSTDInBuffer {
        var src: UnsafeRawPointer?
        var size: Int
        var pos: Int
    }

    private struct ZSTDOutBuffer {
        var dst: UnsafeMutableRawPointer?
        var size: Int
        var pos: Int
    }

    private let handle: UnsafeMutableRawPointer?
    private let fnGetFrameContentSize: FnGetFrameContentSize?
    private let fnDecompress: FnDecompress?
    private let fnCompress: FnCompress?
    private let fnCompressBound: FnCompressBound?
    private let fnIsError: FnIsError?
    private let fnGetErrorName: FnGetErrorName?
    private let fnCreateDStream: FnCreateDStream?
    private let fnFreeDStream: FnFreeDStream?
    private let fnDecompressStream: FnDecompressStream?

    public static let zstdMagic: [UInt8] = [0x28, 0xB5, 0x2F, 0xFD]

    private init() {
        var candidatePaths: [String] = []
        if let frameworks = Bundle.main.privateFrameworksPath {
            candidatePaths.append("\(frameworks)/libzstd.1.dylib")
            candidatePaths.append("\(frameworks)/libzstd.dylib")
        }
        candidatePaths.append(contentsOf: [
            "/opt/homebrew/opt/zstd/lib/libzstd.1.dylib",
            "/opt/homebrew/opt/zstd/lib/libzstd.dylib",
            "/opt/homebrew/lib/libzstd.dylib",
            "/usr/local/opt/zstd/lib/libzstd.1.dylib",
            "/usr/local/lib/libzstd.dylib",
            "libzstd.1.dylib",
            "libzstd.dylib"
        ])

        var opened: UnsafeMutableRawPointer?
        for path in candidatePaths {
            if let h = dlopen(path, RTLD_LAZY | RTLD_LOCAL) {
                opened = h
                break
            }
        }
        self.handle = opened

        if let h = opened {
            self.fnGetFrameContentSize = dlsym(h, "ZSTD_getFrameContentSize").map { unsafeBitCast($0, to: FnGetFrameContentSize.self) }
            self.fnDecompress = dlsym(h, "ZSTD_decompress").map { unsafeBitCast($0, to: FnDecompress.self) }
            self.fnCompress = dlsym(h, "ZSTD_compress").map { unsafeBitCast($0, to: FnCompress.self) }
            self.fnCompressBound = dlsym(h, "ZSTD_compressBound").map { unsafeBitCast($0, to: FnCompressBound.self) }
            self.fnIsError = dlsym(h, "ZSTD_isError").map { unsafeBitCast($0, to: FnIsError.self) }
            self.fnGetErrorName = dlsym(h, "ZSTD_getErrorName").map { unsafeBitCast($0, to: FnGetErrorName.self) }
            self.fnCreateDStream = dlsym(h, "ZSTD_createDStream").map { unsafeBitCast($0, to: FnCreateDStream.self) }
            self.fnFreeDStream = dlsym(h, "ZSTD_freeDStream").map { unsafeBitCast($0, to: FnFreeDStream.self) }
            self.fnDecompressStream = dlsym(h, "ZSTD_decompressStream").map { unsafeBitCast($0, to: FnDecompressStream.self) }
        } else {
            self.fnGetFrameContentSize = nil
            self.fnDecompress = nil
            self.fnCompress = nil
            self.fnCompressBound = nil
            self.fnIsError = nil
            self.fnGetErrorName = nil
            self.fnCreateDStream = nil
            self.fnFreeDStream = nil
            self.fnDecompressStream = nil
        }
    }

    public var isNativeLibraryLoaded: Bool {
        fnDecompress != nil && fnIsError != nil
    }

    public static func isZstdCompressed(_ data: Data) -> Bool {
        data.count >= 4 && Array(data.prefix(4)) == zstdMagic
    }

    public func decompress(_ data: Data) throws -> Data {
        guard !data.isEmpty else { return Data() }
        if !Self.isZstdCompressed(data) {
            return data
        }

        if let getSize = fnGetFrameContentSize,
           let decompressFn = fnDecompress,
           let isError = fnIsError {
            let contentSize = data.withUnsafeBytes { ptr in
                getSize(ptr.baseAddress!, data.count)
            }
            let zstdContentSizeUnknown = UInt64.max // (0ULL - 1)
            let zstdContentSizeError = UInt64.max - 1 // (0ULL - 2)

            if contentSize != zstdContentSizeUnknown && contentSize != zstdContentSizeError && contentSize < 64 * 1024 * 1024 {
                var output = Data(count: Int(contentSize))
                let result = output.withUnsafeMutableBytes { outPtr in
                    data.withUnsafeBytes { inPtr in
                        decompressFn(outPtr.baseAddress!, Int(contentSize), inPtr.baseAddress!, data.count)
                    }
                }
                if isError(result) != 0 {
                    let msg = fnGetErrorName.map { String(cString: $0(result)) } ?? "error \(result)"
                    throw ZstdError.decompressionFailed(msg)
                }
                output.count = result
                return output
            }

            // Streaming fallback for frames with unknown content size
            if let createStream = fnCreateDStream,
               let freeStream = fnFreeDStream,
               let streamDecompress = fnDecompressStream,
               let dstream = createStream() {
                defer { _ = freeStream(dstream) }
                var resultData = Data()
                let outChunkCount = 65536
                var outChunk = Data(count: outChunkCount)
                try data.withUnsafeBytes { inPtr in
                    var inBuf = ZSTDInBuffer(src: inPtr.baseAddress, size: data.count, pos: 0)
                    while inBuf.pos < inBuf.size {
                        let status: Int = outChunk.withUnsafeMutableBytes { outPtr in
                            var outBuf = ZSTDOutBuffer(dst: outPtr.baseAddress, size: outChunkCount, pos: 0)
                            let ret = withUnsafeMutablePointer(to: &outBuf) { outBufPtr in
                                withUnsafeMutablePointer(to: &inBuf) { inBufPtr in
                                    streamDecompress(dstream, outBufPtr, inBufPtr)
                                }
                            }
                            if outBuf.pos > 0 {
                                resultData.append(outPtr.bindMemory(to: UInt8.self).baseAddress!, count: outBuf.pos)
                            }
                            return ret
                        }
                        if isError(status) != 0 {
                            let msg = fnGetErrorName.map { String(cString: $0(status)) } ?? "error \(status)"
                            throw ZstdError.decompressionFailed(msg)
                        }
                        if status == 0 { break }
                    }
                }
                return resultData
            }
        }

        // CLI fallback if libzstd dylib is not present
        return try decompressViaCLI(data)
    }

    public func compress(_ data: Data, level: Int32 = 3) throws -> Data {
        guard let compressFn = fnCompress,
              let boundFn = fnCompressBound,
              let isError = fnIsError else {
            throw ZstdError.libraryUnavailable
        }
        let maxDstSize = boundFn(data.count)
        var output = Data(count: maxDstSize)
        let result = output.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { inPtr in
                compressFn(outPtr.baseAddress!, maxDstSize, inPtr.baseAddress!, data.count, level)
            }
        }
        if isError(result) != 0 {
            let msg = fnGetErrorName.map { String(cString: $0(result)) } ?? "error \(result)"
            throw ZstdError.compressionFailed(msg)
        }
        output.count = result
        return output
    }

    private func decompressViaCLI(_ data: Data) throws -> Data {
        let candidates = ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd", "/usr/bin/zstd"]
        guard let bin = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw ZstdError.libraryUnavailable
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["-d", "--stdout", "-q"]
        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        try proc.run()
        inPipe.fileHandleForWriting.write(data)
        try? inPipe.fileHandleForWriting.close()
        let output = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw ZstdError.decompressionFailed(errText)
        }
        return output
    }
}
