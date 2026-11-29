import AppKit
import Foundation

enum BrowserMeetingDetectionService {
    static let browserApps: Set<String> = ["com.google.Chrome", "com.google.Chrome.canary", "com.apple.Safari", "com.brave.Browser", "com.microsoft.edgemac"]

    static func browserPage(bundleID: String) -> (page: (title: String, url: String)?, failure: String?) {
        let tab = bundleID == "com.apple.Safari" ? "current tab of front window" : "active tab of front window"
        let titleProperty = bundleID == "com.apple.Safari" ? "name" : "title"
        let source = """
        with timeout of 3 seconds
            tell application id "\(bundleID)"
                return {\(titleProperty) of \(tab), URL of \(tab)}
            end tell
        end timeout
        """
        var error: NSDictionary?
        guard let script = NSAppleScript(source: source) else { return (nil, "Browser detection unavailable") }
        let result = script.executeAndReturnError(&error)
        if let error {
            let code = error[NSAppleScript.errorNumber] as? Int ?? 0
            if code == -1743 {
                return (nil, "Allow browser Automation in Settings")
            }
            return (nil, "Could not read browser tab (\(code))")
        }
        guard result.numberOfItems == 2,
              let title = result.atIndex(1)?.stringValue,
              let url = result.atIndex(2)?.stringValue else { return (nil, "Could not read browser tab") }
        return ((title, url), nil)
    }

    nonisolated static func platform(for page: (title: String, url: String)) -> String? {
        guard let url = URL(string: page.url),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host?.lowercased() else { return nil }
        let path = url.path.lowercased()
        let title = page.title.lowercased()
        func matches(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }
        if matches("meet.google.com") {
            let code = try? NSRegularExpression(pattern: #"^/(?:meet/)?[a-z]{3}-[a-z]{4}-[a-z]{3}/?$"#)
            let hasCode = code?.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil
            if hasCode || path.hasPrefix("/lookup/") { return "Google Meet" }
        }
        if matches("zoom.us") && ["/j/", "/wc/join/", "/my/"].contains(where: path.hasPrefix) { return "Zoom" }
        let isTeams = ["teams.microsoft.com", "teams.cloud.microsoft", "teams.live.com"].contains(where: matches)
        if isTeams {
            // Teams can keep the meeting route in the URL fragment after opening its web client.
            let fragment = (URLComponents(url: url, resolvingAgainstBaseURL: false)?.fragment ?? "").lowercased()
            let fragmentPath = String(fragment.split(separator: "?", maxSplits: 1).first ?? "")
            let routes = [path, fragmentPath]
            let meetingPrefixes = ["/l/meetup-join/", "/meetup-join/", "/meet/", "/meeting/"]
            let hasMeetingRoute = routes.contains { route in
                meetingPrefixes.contains { route.hasPrefix($0) && route.count > $0.count }
            }
            if hasMeetingRoute || title.hasPrefix("meeting |") || title.hasPrefix("call |") {
                return "Microsoft Teams"
            }
        }
        if matches("webex.com") && ["/meet/", "/join/", "/m.php"].contains(where: path.hasPrefix) { return "Webex" }
        if matches("meet.goto.com") && path.count > 1 { return "GoTo Meeting" }
        if matches("gotomeet.me") && path.count > 1 { return "GoTo Meeting" }
        if matches("whereby.com") && path.count > 1 && !["/", "/pricing", "/login", "/signup"].contains(path) { return "Whereby" }
        if matches("meet.jit.si") && path.count > 1 && path != "/static" { return "Jitsi Meet" }
        if matches("web.skype.com") && (path.hasPrefix("/call/") || title.contains("in a call")) { return "Skype" }
        if matches("discord.com") && title.contains("voice channel") { return "Discord" }
        if matches("slack.com") && title.contains("huddle") { return "Slack Huddle" }
        return nil
    }
}
