import Foundation
import CoreFoundation
#if !HISTORY_REGRESSION
import AppKit
import SwiftUI
#endif

/// Redact copies at the history boundary, never the live editor or the files on disk.
enum HistoryText {
    private static let label = #"\b(?:[\w.-]*(?:token|password|passwd|secret|api[_ -]?key|access[_ -]?key|credential|session[_-]?id)|pwd|authorization|cookie|비밀번호|암호|토큰)["']?"#
    // Each quoted branch consumes escaped characters (including escaped quotes), or runs
    // to EOF if no closing delimiter exists. Do not let an unquoted branch take over.
    private static let value = #"(?:"(?:[^"\\]++|\\[\s\S])*(?:"|\\?\z)|'(?:[^'\\]++|\\[\s\S])*(?:'|\\?\z)|[^"'\r\n][^\r\n]*)"#
    private static let padding = #"[ \t]*+(?:(?:\r\n|\r|\n)[ \t]*+)*+"#
    private static let foldedScheme = #"(?:bearer|basic)[ \t]*+(?:\r\n|\r|\n)"# + padding
    private static let assignment = try! NSRegularExpression(
        // Match folded Authorization first so the general assignment cannot mask
        // just the scheme and leave the credential on the continuation line.
        pattern: #"\bauthorization["']?[ \t]*:"# + padding + "(" + foldedScheme + value + #"[^\r\n]*)"#
            + "|" + label + #"(?:[ \t]*[:=]|[ \t]+value=)"# + padding + "(" + value + ")",
        options: .caseInsensitive)
    private static let newline = try! NSRegularExpression(pattern: #"\r\n|\r|\n"#)
    private static let rules: [(NSRegularExpression, String)] = [
        (#"(?<=://)[^/\s?#@]+@"#, "[masked]@"),
        (#"\b(?:bearer|basic)\s+[^\s\"',;]+|(?:sk-|sk_|gh[pousr]_|github_pat_|xox[baprs]-|AKIA|AIza|eyJ|glpat-|jkrp_|jkop_)[\w./+=-]{5,}"#, "[masked]"),
        ("(" + label + #"[ \t]+(?:value=)?)(?![:=])(?:"[^"\r\n]*"?|'[^'\r\n]*'?|[^\s,;"'&]+)"#, "$1[masked]")
    ].map { (try! NSRegularExpression(pattern: $0.0, options: .caseInsensitive), $0.1) }
    private static let ansi = try! NSRegularExpression(pattern: #"\x1b\[[0-?]*[ -/]*[@-~]"#)
    private static let privateKey = try! NSRegularExpression(pattern: #"(?s)-----BEGIN [^-\n]*PRIVATE KEY-----.*?(?:-----END [^-\n]*PRIVATE KEY-----|\z)"#,
                                                             options: .caseInsensitive)

    static func sanitized(_ text: String) -> String {
        let clean = ansi.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        let maskedKeys = privateKey.stringByReplacingMatches(in: clean, range: NSRange(clean.startIndex..., in: clean), withTemplate: "[masked]")
        let original = maskedKeys as NSString
        let result = NSMutableString(string: maskedKeys)
        for match in assignment.matches(in: maskedKeys, range: NSRange(location: 0, length: original.length)).reversed() {
            let folded = match.range(at: 1)
            let span = folded.location != NSNotFound ? folded : match.range(at: 2)
            let lineBreaks = newline.matches(in: maskedKeys, range: span).map { original.substring(with: $0.range) }.joined()
            result.replaceCharacters(in: span, with: "[masked]" + lineBreaks)
        }
        return rules.reduce(result as String) { value, rule in
            rule.0.stringByReplacingMatches(in: value, range: NSRange(value.startIndex..., in: value), withTemplate: rule.1)
        }
    }
}

/// One line of the record agent.py keeps: what the user asked, what was really done, what Claude answered.
struct Entry: Equatable {
    enum Kind: String { case ask, did, failed, refused, said, error, stopped, submission }
    let time: Double, kind: Kind, text: String
    var date: Date { Date(timeIntervalSince1970: time) }

    var recall: String? { kind == .ask ? text : nil }

    private static func taskID(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              !["f", "d"].contains(String(cString: number.objCType)), let id = number as? Int, id > 0 else { return nil }
        return id
    }

    private static func checkpoint(_ text: String, task: Int?) -> (label: String, origin: Int)? {
        guard let evidence = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let origin = taskID(evidence["submission_task"]), let status = evidence["submission"] as? String else { return nil }
        let label: String
        switch status {
        case "not_dispatched": label = "전송 실행 안 함"
        case "dispatch_unknown": label = "전송 실행 여부 미확인"
        case "attempted_unconfirmed": label = "전송 시도 · 결과 미확인"
        case "message_observed": label = "메시지 표시 확인"
        case "reply_observed": label = "답변 확인"
        default: return nil
        }
        // Legacy records lack the enclosing task. Never present them as a new observation.
        let prefix = task == origin ? "" : (task == nil ? "과거 기록 · " : "이전 작업 기록 · ")
        return (prefix + label, origin)
    }

    static func parse(_ data: Data) -> [Entry] {
        parsed(data).entries
    }

    fileprivate static func parsed(_ data: Data) -> (entries: [Entry], leadingCheckpoint: Bool) {
        var entries: [Entry] = []
        var hidden = Set<Int>()
        var candidates: [Int?: [Int]] = [:]
        var askTask: Int?
        var sawAsk = false, validAsk = false, leadingCheckpoint = false
        for line in data.split(separator: 10) {
            guard String(data: line, encoding: .utf8) != nil,
                  let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let raw = row["kind"] as? String, let kind = Kind(rawValue: raw) else { continue }
            // Even an invalid ask row is a boundary if its kind is readable.
            if kind == .ask {
                sawAsk = true
                validAsk = false
                candidates.removeAll()
                askTask = nil
            }
            guard let time = row["time"] as? NSNumber, CFGetTypeID(time) != CFBooleanGetTypeID(),
                  (0..<253402300800).contains(time.doubleValue),
                  let text = row["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let task = taskID(row["task"])
            guard row["task"] == nil || task != nil else { continue }
            let display: String
            if kind == .submission {
                guard let evidence = checkpoint(text, task: task) else { continue }
                display = evidence.label
                if !sawAsk { leadingCheckpoint = true }
                let target = task ?? evidence.origin
                // The writer emits one terminal said per request. With no task tags,
                // only use ordering when a single candidate exists and nothing conflicts.
                if let tagged = candidates[target] {
                    if tagged.count == 1 { hidden.insert(tagged[0]) }
                    candidates[target] = [] // do not associate a repeated checkpoint with an untagged row
                } else if validAsk, candidates.keys.allSatisfy({ $0 == nil }), let legacy = candidates[nil], legacy.count == 1 {
                    hidden.insert(legacy[0])
                    candidates.removeValue(forKey: nil)
                    candidates[target] = []
                }
            } else {
                display = HistoryText.sanitized(text)
                switch kind {
                case .ask: askTask = task; validAsk = true
                case .said: candidates[task ?? askTask, default: []].append(entries.count)
                default: break
                }
            }
            entries.append(Entry(time: time.doubleValue, kind: kind, text: display))
        }
        return (entries.enumerated().compactMap { hidden.contains($0.offset) ? nil : $0.element }, leadingCheckpoint)
    }
}

struct HistoryReader {
    private struct File: Equatable {
        let url: URL, size: Int?, modified: Date?
    }
    private var seen: [File]?

    private static func adjacent(_ older: URL, _ newer: URL) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        func day(_ url: URL) -> Date? {
            let name = url.deletingPathExtension().lastPathComponent
            guard name.utf8.count == 10, name.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"#, options: .regularExpression) != nil else { return nil }
            let parts = name.split(separator: "-").compactMap { Int($0) }
            guard let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])),
                  calendar.dateComponents([.year, .month, .day], from: date) == DateComponents(year: parts[0], month: parts[1], day: parts[2]) else { return nil }
            return date
        }
        guard let first = day(older), let second = day(newer) else { return false }
        return calendar.date(byAdding: .day, value: 1, to: first) == second
    }

    mutating func reload(_ folder: URL, read: (URL) throws -> Data = { try Data(contentsOf: $0) }) -> [Entry]? {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))) ?? []
        let files = urls.sorted { $0.path > $1.path }.compactMap { url -> File? in
            guard url.pathExtension == "jsonl", let info = try? url.resourceValues(forKeys: keys),
                  info.isRegularFile == true, info.isSymbolicLink != true else { return nil }
            return File(url: url, size: info.fileSize, modified: info.contentModificationDate)
        }
        guard files != seen else { return nil }
        seen = files
        // A terminal answer and its checkpoint may straddle midnight.
        var found: [Entry] = []
        var continuation: (url: URL, data: Data, entries: [Entry])?
        for file in files {
            guard var data = try? read(file.url) else {
                seen = nil
                if let buffered = continuation { found = buffered.entries + found }
                continuation = nil
                continue
            }
            if let buffered = continuation {
                if Self.adjacent(file.url, buffered.url), !data.isEmpty {
                    data.append(10); data.append(buffered.data)
                } else {
                    found = buffered.entries + found
                }
            }
            let parsed = Entry.parsed(data)
            // Only a checkpoint before a request boundary can replace a previous day's answer.
            if parsed.leadingCheckpoint {
                continuation = (file.url, data, parsed.entries)
                continue
            }
            continuation = nil
            found = parsed.entries + found
            if found.count >= 500 { break }
        }
        if let buffered = continuation { found = buffered.entries + found }
        return Array(found.suffix(500))
    }
}

#if !HISTORY_REGRESSION
final class HistoryModel: ObservableObject {
    @Published var entries: [Entry] = []
    private let folder: URL
    private var reader = HistoryReader()

    init(folder: URL = Bridge.home.appending(path: "history")) { self.folder = folder }

    func reload() {
        if let latest = reader.reload(folder) { entries = latest }
    }
}

/// A chat of its own for the record. It never takes the keyboard, so the user's app stays the one Claude works in.
final class HistoryPanel: NSPanel {
    private let model = HistoryModel()
    private var timer: Timer?

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 420, height: 560),
                   styleMask: [.titled, .closable, .resizable, .nonactivatingPanel], backing: .buffered, defer: true)
        title = "작업 기록"
        level = .normal
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        contentMinSize = NSSize(width: 300, height: 240)
        contentView = NSHostingView(rootView: HistoryView(model: model))
        center()
        setFrameAutosaveName("history")
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func open() {
        model.reload()
        orderFrontRegardless()
        timer?.invalidate()
        timer = .scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.model.reload() }
    }

    override func close() {
        timer?.invalidate()
        timer = nil
        super.close()
    }

    /// Unlike the bar it can lie under other windows, so being inside its frame is not enough.
    func isOnTop(at point: NSPoint) -> Bool {
        isVisible && NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == windowNumber
    }
}

struct HistoryView: View {
    @ObservedObject var model: HistoryModel

    var body: some View {
        if model.entries.isEmpty {
            Text("아직 기록이 없어.\n명령을 하면 여기에 쌓여.").multilineTextAlignment(.center).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(model.entries.enumerated()), id: \.offset) { index, entry in
                        if index == 0 || !Calendar.current.isDate(entry.date, inSameDayAs: model.entries[index - 1].date) {
                            Text(entry.date.formatted(.dateTime.month().day().weekday().locale(Locale(identifier: "ko_KR"))))
                                .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.top, 8)
                        }
                        row(entry)
                    }
                }
                .textSelection(.enabled)
                .padding(14)
            }
            .defaultScrollAnchor(.bottom)
        }
    }

    @ViewBuilder private func row(_ entry: Entry) -> some View {
        switch entry.kind {
        case .ask:
            HStack(alignment: .bottom, spacing: 6) {
                Spacer(minLength: 40)
                time(entry)
                bubble(entry.text, Color.accentColor.opacity(0.22))
            }.padding(.top, 10)
        case .said, .error:
            HStack(alignment: .bottom, spacing: 6) {
                bubble(entry.text, entry.kind == .error ? Color.red.opacity(0.18) : Color.primary.opacity(0.08))
                time(entry)
                Spacer(minLength: 40)
            }
        case .submission:
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "clock.arrow.circlepath").font(.caption2).frame(width: 14).accessibilityLabel("전송 기록")
                Text(verbatim: entry.text).font(.callout.weight(.medium))
                Spacer(minLength: 0)
                time(entry)
            }.padding(.horizontal, 4)
        case .did, .failed, .refused, .stopped:
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: entry.kind == .did ? "checkmark" : entry.kind == .stopped ? "stop.fill" : "xmark")
                    .font(.caption2).foregroundStyle(entry.kind == .did ? Color.green : .orange).frame(width: 14)
                    .accessibilityLabel(entry.kind == .did ? "했음" : "안 됨")
                Text(verbatim: entry.text).font(.callout).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                time(entry)
            }.padding(.horizontal, 4)
        }
    }

    private func bubble(_ text: String, _ color: Color) -> some View {
        Text(verbatim: text).padding(.horizontal, 12).padding(.vertical, 8).background(color, in: .rect(cornerRadius: 14))
    }

    private func time(_ entry: Entry) -> some View {
        Text(entry.date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute())).font(.caption2).monospacedDigit().foregroundStyle(.tertiary)
    }
}
#endif
