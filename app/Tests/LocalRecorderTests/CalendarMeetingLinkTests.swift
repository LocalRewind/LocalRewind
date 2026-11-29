import EventKit
import XCTest
@testable import LocalRecorder

final class CalendarMeetingLinkTests: XCTestCase {
    func testScansPastOrdinaryLinksInEachTextField() {
        let event = EKEvent(eventStore: EKEventStore())
        for field in ["location", "notes"] {
            event.location = nil
            event.notes = nil
            let text = "Details https://example.org then https://us02.zoom.us/j/123.;"
            if field == "location" { event.location = text } else { event.notes = text }
            let link = CalendarMeetingLink.extract(for: event)
            XCTAssertEqual(link?.url.absoluteString, "https://us02.zoom.us/j/123")
            XCTAssertEqual(link?.provider, "Zoom")
        }
    }

    func testPrefersEventURLThenLocationThenNotes() {
        let event = EKEvent(eventStore: EKEventStore())
        event.url = URL(string: "https://meet.google.com/abc-defg-hij")
        event.location = "https://teams.cloud.microsoft/meet/123"
        event.notes = "https://zoom.us/j/123"
        XCTAssertEqual(CalendarMeetingLink.extract(for: event)?.provider, "Google Meet")
        event.url = URL(string: "https://example.org")
        XCTAssertEqual(CalendarMeetingLink.extract(for: event)?.provider, "Microsoft Teams")
        event.location = nil
        XCTAssertEqual(CalendarMeetingLink.extract(for: event)?.provider, "Zoom")
    }

    func testProviderDomainsAndSubdomains() {
        let event = EKEvent(eventStore: EKEventStore())
        let providers = [
            "zoom.us": "Zoom", "meet.google.com": "Google Meet",
            "teams.microsoft.com": "Microsoft Teams", "teams.cloud.microsoft": "Microsoft Teams",
            "teams.live.com": "Microsoft Teams", "webex.com": "Webex",
            "whereby.com": "Whereby", "gotomeeting.com": "GoTo Meeting",
            "gotomeet.me": "GoTo Meeting", "bluejeans.com": "BlueJeans", "meet.jit.si": "Jitsi Meet"
        ]
        for (domain, provider) in providers {
            for host in [domain, "sub.\(domain)"] {
                event.notes = "https://\(host)/meeting"
                XCTAssertEqual(CalendarMeetingLink.extract(for: event)?.provider, provider)
            }
            event.notes = "https://\(domain).example.org/meeting https://fake\(domain)/meeting"
            XCTAssertNil(CalendarMeetingLink.extract(for: event))
        }
        event.notes = nil
        XCTAssertNil(CalendarMeetingLink.extract(for: event))
    }
}
