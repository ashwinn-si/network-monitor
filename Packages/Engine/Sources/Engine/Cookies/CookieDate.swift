import Foundation

/// The tolerant date algorithm of RFC 6265 5.1.1, as browsers implement it.
enum CookieDate {
    private static let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]

    static func parse(_ text: String) -> Date? {
        var time: (Int, Int, Int)?
        var day: Int?, month: Int?, year: Int?
        for token in text.utf8.split(whereSeparator: isDelimiter) {
            if time == nil, let found = clock(token) { time = found; continue }
            let digits = token.prefix { isDigit($0) }
            if day == nil, (1...2).contains(digits.count), let value = number(digits) { day = value; continue }
            if month == nil, digits.isEmpty, token.count >= 3,
               let index = months.firstIndex(of: String(decoding: token.prefix(3), as: UTF8.self).lowercased()) {
                month = index + 1; continue
            }
            if year == nil, digits.count == 2 || digits.count == 4, let value = number(digits) { year = value }
        }
        guard let time, let day, let month, var year else { return nil }
        if (70...99).contains(year) { year += 1900 } else if (0...69).contains(year) { year += 2000 }
        guard (1...31).contains(day), year >= 1601, time.0 <= 23, time.1 <= 59, time.2 <= 59 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: time.0, minute: time.1, second: time.2))
    }

    private static func isDigit(_ byte: UInt8) -> Bool { byte >= 48 && byte <= 57 }
    private static func isDelimiter(_ byte: UInt8) -> Bool {
        byte == 9 || (0x20...0x2F).contains(byte) || (0x3B...0x40).contains(byte) || (0x5B...0x60).contains(byte) || (0x7B...0x7E).contains(byte)
    }
    private static func number(_ digits: Substring.UTF8View.SubSequence) -> Int? { Int(String(decoding: digits, as: UTF8.self)) }

    private static func clock(_ token: Substring.UTF8View.SubSequence) -> (Int, Int, Int)? {
        let parts = token.split(separator: UInt8(ascii: ":"), omittingEmptySubsequences: false)
        guard parts.count >= 3 else { return nil }
        let last = parts[2].prefix { isDigit($0) }
        guard (1...2).contains(parts[0].count), (1...2).contains(parts[1].count), (1...2).contains(last.count),
              let hour = Int(String(decoding: parts[0], as: UTF8.self)), let minute = Int(String(decoding: parts[1], as: UTF8.self)),
              let second = Int(String(decoding: last, as: UTF8.self)) else { return nil }
        return (hour, minute, second)
    }
}
