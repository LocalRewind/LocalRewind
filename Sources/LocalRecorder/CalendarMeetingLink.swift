import EventKit
import Foundation

enum CalendarMeetingLink {
    static func extract(for event: EKEvent) -> (url: URL, provider: String)? {
        if let url = event.url, let provider = provider(for: url) { return (url, provider) }
        let text = [event.location, event.notes].compactMap { $0 }.joined(separator: "\n")
        let pattern = #"https?://[^\s<>\]\[\)\}\",]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text),
                  let url = URL(string: String(text[range]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;"))),
                  let provider = provider(for: url) else { continue }
            return (url, provider)
        }
        return nil
    }

    private static func provider(for url: URL) -> String? {
        guard let host = url.host?.lowercased() else { return nil }
        let providers: [(domains: [String], name: String)] = [
            (["zoom.us"], "Zoom"),
            (["meet.google.com"], "Google Meet"),
            (["teams.microsoft.com", "teams.cloud.microsoft", "teams.live.com"], "Microsoft Teams"),
            (["webex.com"], "Webex"),
            (["whereby.com"], "Whereby"),
            (["gotomeeting.com", "gotomeet.me"], "GoTo Meeting"),
            (["bluejeans.com"], "BlueJeans"),
            (["meet.jit.si"], "Jitsi Meet")
        ]
        for provider in providers where provider.domains.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
            return provider.name
        }
        return nil
    }

}
