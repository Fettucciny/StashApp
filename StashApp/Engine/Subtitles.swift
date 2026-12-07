import Foundation

/// One line (or block) of subtitle text and when it shows.
struct SubtitleCue: Equatable {
    var start: Double
    var end: Double
    var text: String
}

/// A text subtitle track inside the file.
struct SubtitleTrack: Equatable {
    var index: Int
    var language: String
    var title: String
    var codec: String
}

enum Subtitles {
    /// Plain text from what a file stores: ASS dialogue lines lose their leading fields and
    /// override blocks, SRT / WebVTT text loses its tags.
    static func clean(_ raw: String, ass: Bool) -> String {
        var text = raw
        if ass {
            // ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text
            let fields = text.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
            if fields.count == 9 { text = String(fields[8]) }
            text = text.replacingOccurrences(of: "\\N", with: "\n")
                .replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\h", with: " ")
        }
        text = strip(text, from: "{", to: "}")
        if !ass { text = strip(text, from: "<", to: ">") }
        let lines = text.replacingOccurrences(of: "\r", with: "")
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return lines.joined(separator: "\n")
    }

    private static func strip(_ text: String, from open: Character, to close: Character) -> String {
        guard text.contains(open) else { return text }
        var out = ""
        var depth = 0
        for character in text {
            if character == open {
                depth += 1
            } else if character == close, depth > 0 {
                depth -= 1
            } else if depth == 0 {
                out.append(character)
            }
        }
        return out
    }

    /// Reads a whole SRT or WebVTT file.
    static func parse(_ data: Data) -> [SubtitleCue] {
        var text = String(data: data, encoding: .utf8)
        if text == nil {
            // older files are often in a regional encoding: let the system work it out
            var converted: NSString?
            NSString.stringEncoding(for: data, encodingOptions: nil, convertedString: &converted, usedLossyConversion: nil)
            text = converted as String?
        }
        guard let text else { return [] }
        var cues: [SubtitleCue] = []
        var start = 0.0, end = 0.0
        var lines: [String] = []
        var open = false
        func close() {
            if open {
                let body = clean(lines.joined(separator: "\n"), ass: false)
                if !body.isEmpty, end > start { cues.append(SubtitleCue(start: start, end: end, text: body)) }
            }
            open = false
            lines = []
        }
        for line in text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let arrow = trimmed.range(of: "-->") {
                // the line before a timing line is the cue's number or name, not text
                if open, !lines.isEmpty { lines.removeLast() }
                close()
                let left = trimmed[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces)
                let right = trimmed[arrow.upperBound...].trimmingCharacters(in: .whitespaces)
                    .split(separator: " ").first.map(String.init) ?? ""
                if let a = seconds(left), let b = seconds(right) {
                    start = a
                    end = b
                    open = true
                }
            } else if trimmed.isEmpty {
                // a blank line ends the text of a cue (the number of the next one follows)
                if open, !lines.isEmpty { lines.append("") }
            } else if open {
                lines.append(trimmed)
            }
        }
        close()
        return cues.sorted { $0.start < $1.start }
    }

    /// "01:02:03,456", "02:03.456" -> seconds.
    static func seconds(_ stamp: String) -> Double? {
        let parts = stamp.replacingOccurrences(of: ",", with: ".").split(separator: ":")
        guard (2...3).contains(parts.count) else { return nil }
        var total = 0.0
        for part in parts {
            guard let value = Double(part) else { return nil }
            total = total * 60 + value
        }
        return total
    }

    /// The text showing at `time` (cues sorted by start), or "".
    static func text(in cues: [SubtitleCue], at time: Double) -> String {
        var showing: [String] = []
        for cue in cues {
            if cue.start > time { break }
            if time < cue.end { showing.append(cue.text) }
        }
        return showing.joined(separator: "\n")
    }
}
