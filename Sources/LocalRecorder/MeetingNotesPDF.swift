import AppKit
import CoreText

/// A local, searchable PDF with fixed print colors and flowing, multipage text.
@MainActor
enum MeetingNotesPDF {
    static func filename(title: String) -> String {
        let cleaned = title.components(separatedBy: .init(charactersIn: "/\\:\n\r\t")).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String((cleaned.isEmpty ? "Meeting notes" : cleaned).prefix(100)) + ".pdf"
    }

    static func data(title: String, date: Date, duration: String, summary: MeetingSummary?, notes: [MeetingTimelineItem]) throws -> Data {
        let text = NSMutableAttributedString()
        let ink = NSColor(calibratedRed: 0.13, green: 0.18, blue: 0.24, alpha: 1)
        let accent = NSColor(calibratedRed: 0.12, green: 0.38, blue: 0.43, alpha: 1)
        func append(_ value: String, size: CGFloat = 11, weight: NSFont.Weight = .regular, color: NSColor? = nil, before: CGFloat = 0) {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 4
            paragraph.paragraphSpacing = 10
            paragraph.paragraphSpacingBefore = before
            text.append(NSAttributedString(string: value + "\n", attributes: [
                .font: NSFont.systemFont(ofSize: size, weight: weight),
                .foregroundColor: color ?? ink, .paragraphStyle: paragraph
            ]))
        }
        append(title, size: 28, weight: .bold)
        append("\(date.formatted(date: .long, time: .shortened))  •  \(duration)", size: 10, color: accent)
        if let summary {
            append("Summary", size: 17, weight: .semibold, color: accent, before: 16)
            append(summary.summary)
            if !summary.actionItems.isEmpty {
                append("Action items", size: 17, weight: .semibold, color: accent, before: 14)
                for (index, item) in summary.actionItems.enumerated() { append("\(index + 1).  \(item)") }
            }
        }
        if !notes.isEmpty {
            append("Meeting notes", size: 17, weight: .semibold, color: accent, before: 16)
            for note in notes {
                append("\(timestamp(note.startTime)) – \(timestamp(note.endTime))  ·  \(note.topic)", size: 12, weight: .semibold, before: 8)
                append(note.summary)
            }
        }
        let output = NSMutableData()
        var page = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let consumer = CGDataConsumer(data: output),
              let context = CGContext(consumer: consumer, mediaBox: &page, [kCGPDFContextTitle: title, kCGPDFContextCreator: "Local Rewind"] as CFDictionary) else {
            throw NSError(domain: "MeetingNotesPDF", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not create the PDF."])
        }
        let framesetter = CTFramesetterCreateWithAttributedString(text)
        var offset = 0
        var pageNumber = 0
        while offset < text.length {
            pageNumber += 1
            context.beginPDFPage(nil)
            context.setFillColor(NSColor.white.cgColor)
            context.fill(page)
            context.textMatrix = .identity
            func label(_ value: String, x: CGFloat, y: CGFloat) {
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: value, attributes: [
                    .font: NSFont.systemFont(ofSize: 9, weight: .medium), .foregroundColor: accent
                ]))
                context.textPosition = CGPoint(x: x, y: y)
                CTLineDraw(line, context)
            }
            label("LOCAL REWIND  /  MEETING NOTES", x: 54, y: 753)
            context.setStrokeColor(accent.withAlphaComponent(0.3).cgColor)
            context.setLineWidth(0.5)
            context.move(to: CGPoint(x: 54, y: 740))
            context.addLine(to: CGPoint(x: 558, y: 740))
            context.strokePath()
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: offset, length: 0), CGPath(rect: CGRect(x: 54, y: 62, width: 504, height: 660), transform: nil), nil)
            CTFrameDraw(frame, context)
            let visible = CTFrameGetVisibleStringRange(frame)
            guard visible.length > 0 else {
                context.endPDFPage()
                context.closePDF()
                throw NSError(domain: "MeetingNotesPDF", code: 2, userInfo: [NSLocalizedDescriptionKey: "The meeting notes could not be laid out for export."])
            }
            offset += visible.length
            label("Local Rewind", x: 54, y: 32)
            label("Page \(pageNumber)", x: 510, y: 32)
            context.endPDFPage()
        }
        context.closePDF()
        return output as Data
    }

    private static func timestamp(_ time: TimeInterval) -> String {
        let seconds = time.isFinite ? Int(max(0, min(time, 315_360_000))) : 0
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}
