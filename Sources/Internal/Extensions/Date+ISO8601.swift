//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation

public extension Date {
    var iso8601: String {
        DateFormatter.iso8601.string(from: self)
    }
}

public extension DateFormatter {
    static let iso8601: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .iso8601)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
        return formatter
    }()

    static func iso8601Formatter(for string: String) -> DateFormatter {
        // On iOS 10 and later, this API should be treated withFullTime or withTimeZone for different cases.
        // Otherwise it will accept bad format, for exmaple 2018-04-24XXXXXXXXX
        // Because it will only test the part you asssigned, date, time, timezone.
        // But we should also cover the optional cases. So there is not too much benefit.
//            let formatter = ISO8601DateFormatter()
//            formatter.formatOptions = [.withFullDate]
//            return formatter

        // https://developer.apple.com/documentation/foundation/dateformatter
        // Doesn't support millisecond or uncompleted part for date, time, timezone offset.
        let formats = [
            4: "yyyy",
            7: "yyyy-MM",
            10: "yyyy-MM-dd",
            11: "yyyy-MM-ddZ",
            16: "yyyy-MM-ddZZZZZ",
            19: "yyyy-MM-dd'T'HH:mm:ss",
            25: "yyyy-MM-dd'T'HH:mm:ssZZZZZ",
        ]
        let defaultFormat = "yyyy-MM-dd'T'HH:mm:ssZ"

        let format = formats[string.count] ?? defaultFormat
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .iso8601)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = format
        return formatter
    }
}

public extension String {
    var dateFromISO8601: Date? {
        if let date = simpleDateFromISO8601 {
            return date
        }

        // Removing .SSSS precision if found.
        var string = self
        let regexp = "[.][0-9]+"

        if let range = string.range(of: regexp, options: .regularExpression) {
            string.replaceSubrange(range, with: "")
        }

        return DateFormatter.iso8601Formatter(for: string).date(from: string)
    }

    /// Parses the most common formats without a `DateFormatter`, which is slow
    /// to create.
    ///
    /// Returns nil for anything unusual, even if it might be a valid date.
    private var simpleDateFromISO8601: Date? {
        let characters = Array(utf8)

        /// Reads an integer of `count` digits, after checking `separator`.
        func integer(at offset: Int, count: Int, after separator: Character? = nil) -> Int? {
            if let separator, characters[offset - 1] != separator.asciiValue {
                return nil
            }
            var value = 0
            for character in characters[offset ..< offset + count] {
                guard case UInt8(ascii: "0") ... UInt8(ascii: "9") = character else {
                    return nil
                }
                value = value * 10 + Int(character - UInt8(ascii: "0"))
            }
            return value
        }

        guard
            // yyyy, yyyy-MM, yyyy-MM-dd and yyyy-MM-ddTHH:mm:ss, which might be
            // followed by Z or +00:00.
            [4, 7, 10, 19, 20, 25].contains(characters.count),
            // Avoids the switch from the Julian calendar.
            let year = integer(at: 0, count: 4), year > 1600,
            let month = characters.count >= 7 ? integer(at: 5, count: 2, after: "-") : 1,
            1 ... 12 ~= month,
            let day = characters.count >= 10 ? integer(at: 8, count: 2, after: "-") : 1,
            // The last days of the month are left to the `DateFormatter`,
            // unless we know for sure that they exist.
            1 ... 28 ~= day || (1 ... 30 ~= day && month != 2)
        else {
            return nil
        }

        // Counts the days since 0000-03-01, as starting the year in March moves
        // the leap day to its end.
        let y = month > 2 ? year : year - 1
        let m = month > 2 ? month - 3 : month + 9
        let days = y * 365 + y / 4 - y / 100 + y / 400 + (m * 153 + 2) / 5 + day - 1
        let daysUntil1970 = 719_468
        var seconds = (days - daysUntil1970) * 24 * 60 * 60

        if characters.count >= 19 {
            guard
                let hour = integer(at: 11, count: 2, after: "T"), hour < 24,
                let minute = integer(at: 14, count: 2, after: ":"), minute < 60,
                let second = integer(at: 17, count: 2, after: ":"), second < 60,
                ["", "Z", "+00:00"].contains(String(decoding: characters[19...], as: UTF8.self))
            else {
                return nil
            }
            seconds += (hour * 60 + minute) * 60 + second
        }

        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }
}
