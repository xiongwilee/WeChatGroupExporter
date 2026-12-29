import Foundation

/// Finds web addresses in message text, so they can be opened from the history and from mails.
public enum WebLinks {
    public static func ranges(in text: String) -> [(range: Range<String.Index>, url: URL)] {
        var out: [(Range<String.Index>, URL)] = []
        var from = text.startIndex
        while let found = text.range(of: #"https?://[A-Za-z0-9\-._~:/?#\[\]@!$&'()*+,;=%]+"#, options: [.regularExpression, .caseInsensitive], range: from..<text.endIndex) {
            from = found.upperBound
            var address = text[found]
            // Punctuation and a closing bracket after an address belong to the sentence around it.
            while let last = address.last, ".,;:!?'".contains(last) || (last == ")" && address.filter { $0 == ")" }.count > address.filter { $0 == "(" }.count) {
                address = address.dropLast()
            }
            if let url = URL(string: String(address)), url.host?.isEmpty == false { out.append((address.startIndex..<address.endIndex, url)) }
        }
        return out
    }
}
