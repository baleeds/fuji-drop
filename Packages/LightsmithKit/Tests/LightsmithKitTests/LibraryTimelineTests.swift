@testable import LightsmithKit
import XCTest

/// The scrubber's timeline (`LibraryTimeline`, docs/LIBRARY-DATA-PLAN.md step 5).
final class LibraryTimelineTests: XCTestCase {
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func date(_ year: Int, _ month: Int) -> Date {
        utc.date(from: DateComponents(year: year, month: month, day: 10))!
    }

    func testDaysTakeTheTrackTheirHeightTakes() {
        let timeline = LibraryTimeline([("a", date(2026, 3), 300), ("b", date(2026, 1), 100), ("c", date(2025, 6), 100)])
        XCTAssertEqual(timeline.sections.map(\.start), [0, 0.6, 0.8])
        XCTAssertEqual(timeline.sections.map(\.length), [0.6, 0.2, 0.2])
        XCTAssertEqual(timeline.section(at: 0)?.id, "a")
        XCTAssertEqual(timeline.section(at: 0.59)?.id, "a")
        XCTAssertEqual(timeline.section(at: 0.6)?.id, "b")
        XCTAssertEqual(timeline.section(at: 0.9)?.id, "c")
        XCTAssertEqual(timeline.section(at: 1.5)?.id, "c", "clamped to the track")
        XCTAssertEqual(timeline.section(at: -1)?.id, "a")
        XCTAssertNil(LibraryTimeline().section(at: 0.5))
    }

    func testYearsAreLabelledWhereTheyStartUnlessCrowded() {
        let timeline = LibraryTimeline([("a", date(2026, 3), 50), ("b", date(2025, 12), 10), ("c", date(2024, 6), 30),
                                        ("u", nil, 10)], calendar: utc)
        XCTAssertEqual(timeline.years(spacing: 0).map(\.year), [2026, 2025, 2024])
        XCTAssertEqual(timeline.years(spacing: 0).map(\.position), [0, 0.5, 0.6])
        // 2024 starts only a tenth below 2025: left out at a spacing of a fifth.
        XCTAssertEqual(timeline.years(spacing: 0.2).map(\.year), [2026, 2025])
        XCTAssertEqual(LibraryTimeline.title(of: nil), "Undated")
    }
}
