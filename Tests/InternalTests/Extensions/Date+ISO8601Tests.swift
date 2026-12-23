//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

@testable import ReadiumInternal
import XCTest

class DateISO8601Tests: XCTestCase {
    func testDateFromISO8601() {
        XCTAssertEqual("2019".dateFromISO8601?.timeIntervalSince1970, 1_546_300_800)
        XCTAssertEqual("2019-03".dateFromISO8601?.timeIntervalSince1970, 1_551_398_400)
        XCTAssertEqual("2019-03-12".dateFromISO8601?.timeIntervalSince1970, 1_552_348_800)
        XCTAssertEqual("2019-03-12T07:58:31".dateFromISO8601?.timeIntervalSince1970, 1_552_377_511)
        XCTAssertEqual("2019-03-12T07:58:31Z".dateFromISO8601?.timeIntervalSince1970, 1_552_377_511)
        XCTAssertEqual("2019-03-12T07:58:31+00:00".dateFromISO8601?.timeIntervalSince1970, 1_552_377_511)
        XCTAssertEqual("2019-03-12T07:58:31+01:00".dateFromISO8601?.timeIntervalSince1970, 1_552_373_911)
        XCTAssertEqual("2019-03-12T07:58:31.123Z".dateFromISO8601?.timeIntervalSince1970, 1_552_377_511)
    }

    func testDateFromISO8601IsTheSameAsDateFormatter() {
        for string in ["1605-10-28", "1868-03", "1899-12-31", "1900-02-28", "1970-01-01", "2000-02-29", "2023-12-31T23:59:59Z", "2024-03-01", "2100-03-01", "2019-02-30", "2019/03/12"] {
            XCTAssertEqual(string.dateFromISO8601, DateFormatter.iso8601Formatter(for: string).date(from: string), string)
        }
    }

    func testInvalidDateFromISO8601() {
        for string in ["", "19", "abcd", "2019-13", "2019-03-12T25:00:00"] {
            XCTAssertNil(string.dateFromISO8601, string)
        }
    }
}
