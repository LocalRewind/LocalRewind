import XCTest
@testable import LocalRecorder

final class BrowserMeetingDetectionTests: XCTestCase {
    func testTeamsMeetingRoutesAcrossSupportedDomains() {
        for host in ["teams.microsoft.com", "teams.cloud.microsoft", "teams.live.com"] {
            for route in ["/l/meetup-join/19%3ameeting_example/0", "/meet/123456?p=example", "/v2/?meetingjoin=true#/meet/123456?p=example", "/v2/#/meeting/example", "/_#/l/meetup-join/example"] {
                let url = "https://\(host)\(route)"
                XCTAssertEqual(BrowserMeetingDetectionService.platform(for: ("Project review | Microsoft Teams", url)), "Microsoft Teams", url)
            }
        }
    }

    func testTeamsMeetingTitleOnNewDomain() {
        XCTAssertEqual(BrowserMeetingDetectionService.platform(for: ("Meeting | Project review", "https://teams.cloud.microsoft/v2/")), "Microsoft Teams")
    }

    func testOrdinaryTeamsPagesAndUnrelatedHostsAreNotMeetings() {
        for url in ["https://teams.cloud.microsoft/v2/", "https://teams.microsoft.com/v2/#/chat/123", "https://teams.cloud.microsoft/meet/", "https://teams.cloud.microsoft/v2/#/meeting/", "https://teams.cloud.microsoft.example.org/meet/123", "https://example.org/meet/123", "file://teams.microsoft.com/meet/123"] {
            XCTAssertNil(BrowserMeetingDetectionService.platform(for: ("Microsoft Teams", url)), url)
        }
    }

    func testOtherMeetingProvidersStillMatch() {
        XCTAssertEqual(BrowserMeetingDetectionService.platform(for: ("Weekly review", "https://meet.google.com/abc-defg-hij")), "Google Meet")
        XCTAssertEqual(BrowserMeetingDetectionService.platform(for: ("Zoom", "https://zoom.us/j/123456")), "Zoom")
    }
}
