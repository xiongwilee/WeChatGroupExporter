import Foundation

/// Lightweight wire-format Protobuf parser for WeChat 4.x `chat_room.ext_buffer`
/// to extract group member rosters and per-group display nicknames (`群内昵称`).
public enum ChatRoomProtobufParser {

    public struct MemberEntry: Hashable, Sendable {
        public let wxid: String
        public let groupNickname: String
    }

    /// Parses `chat_room.ext_buffer` blob into `[wxid: groupNickname]` and ordered member list.
    /// In WeChat 4.x WCDB protobuf layout:
    ///   message ChatRoomData {
    ///     repeated Member members = 1;
    ///   }
    ///   message Member {
    ///     string wxid = 1;
    ///     string displayName = 2;
    ///   }
    public static func parseExtBuffer(_ data: Data) -> [MemberEntry] {
        guard !data.isEmpty else { return [] }
        var members: [MemberEntry] = []
        var offset = 0

        while offset < data.count {
            guard let tag = readVarint(data, offset: &offset) else { break }
            let fieldNumber = Int(tag >> 3)
            let wireType = Int(tag & 0x7)

            switch wireType {
            case 0: // Varint
                _ = readVarint(data, offset: &offset)
            case 1: // 64-bit
                offset += 8
            case 2: // Length-delimited
                guard let lenU64 = readVarint(data, offset: &offset) else { return members }
                let len = Int(lenU64)
                guard len >= 0, offset + len <= data.count else { return members }
                let subdata = data.subdata(in: offset..<(offset + len))
                offset += len

                if fieldNumber == 1, let member = parseMemberMessage(subdata) {
                    members.append(member)
                }
            case 5: // 32-bit
                offset += 4
            default:
                return members
            }
        }
        return members
    }

    private static func parseMemberMessage(_ data: Data) -> MemberEntry? {
        var offset = 0
        var wxid = ""
        var displayName = ""

        while offset < data.count {
            guard let tag = readVarint(data, offset: &offset) else { break }
            let fieldNumber = Int(tag >> 3)
            let wireType = Int(tag & 0x7)

            switch wireType {
            case 0:
                _ = readVarint(data, offset: &offset)
            case 1:
                offset += 8
            case 2:
                guard let lenU64 = readVarint(data, offset: &offset) else { return nil }
                let len = Int(lenU64)
                guard len >= 0, offset + len <= data.count else { return nil }
                let slice = data.subdata(in: offset..<(offset + len))
                offset += len

                if fieldNumber == 1, let s = String(data: slice, encoding: .utf8) {
                    wxid = s
                } else if fieldNumber == 2, let s = String(data: slice, encoding: .utf8) {
                    displayName = s
                }
            case 5:
                offset += 4
            default:
                return nil
            }
        }
        guard !wxid.isEmpty else { return nil }
        return MemberEntry(wxid: wxid, groupNickname: displayName)
    }

    /// Encodes a `ChatRoomData` protobuf blob (used by DemoDatasetBuilder & unit tests).
    public static func encodeExtBuffer(members: [MemberEntry]) -> Data {
        var out = Data()
        for member in members {
            var item = Data()
            appendStringField(fieldNumber: 1, value: member.wxid, to: &item)
            if !member.groupNickname.isEmpty {
                appendStringField(fieldNumber: 2, value: member.groupNickname, to: &item)
            }
            appendBytesField(fieldNumber: 1, value: item, to: &out)
        }
        return out
    }

    private static func readVarint(_ data: Data, offset: inout Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while offset < data.count && shift < 64 {
            let byte = data[offset]
            offset += 1
            result |= UInt64(byte & 0x7f) << shift
            if (byte & 0x80) == 0 {
                return result
            }
            shift += 7
        }
        return nil
    }

    private static func appendVarint(_ value: UInt64, to data: inout Data) {
        var v = value
        while v >= 0x80 {
            data.append(UInt8((v & 0x7f) | 0x80))
            v >>= 7
        }
        data.append(UInt8(v))
    }

    private static func appendStringField(fieldNumber: Int, value: String, to data: inout Data) {
        appendBytesField(fieldNumber: fieldNumber, value: Data(value.utf8), to: &data)
    }

    private static func appendBytesField(fieldNumber: Int, value: Data, to data: inout Data) {
        appendVarint(UInt64((fieldNumber << 3) | 2), to: &data)
        appendVarint(UInt64(value.count), to: &data)
        data.append(value)
    }
}
