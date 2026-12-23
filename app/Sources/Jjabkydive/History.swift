import AppKit
import SwiftUI

/// One line of the record agent.py keeps: what the user asked, what was really done, what Claude answered.
struct Entry: Decodable, Equatable {
    enum Kind: String, Decodable { case ask, did, failed, refused, said, error, stopped }
    let time: Double, kind: Kind, text: String
    var date: Date { Date(timeIntervalSince1970: time) }

    static func parse(_ data: Data) -> [Entry] {
        data.split(separator: 10).compactMap { try? JSONDecoder().decode(Entry.self, from: $0) }  // skips a half-written line
    }
}

final class HistoryModel: ObservableObject {
    @Published var entries: [Entry] = []
    private let folder: URL
    private var seen = ""

    init(folder: URL = Bridge.home.appending(path: "history")) { self.folder = folder }

    /// ponytail: the last 500 lines; older ones stay in the files until agent.py deletes them
    func reload() {
        let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "jsonl" }.sorted { $0.path > $1.path }
        let size = files.first.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int } ?? 0
        let now = "\(files.count) \(files.first?.path ?? "") \(size)"
        guard now != seen else { return }
        seen = now
        var found: [Entry] = []
        for file in files where found.count < 500 { found = Entry.parse((try? Data(contentsOf: file)) ?? Data()) + found }
        entries = found.suffix(500)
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
