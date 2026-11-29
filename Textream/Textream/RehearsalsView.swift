import AppKit
import SwiftUI
import os

/// The Rehearsals window: past runs on the left, the selected report on the right.
enum RehearsalsWindow {
    private static var window: NSWindow?
    private static let model = RehearsalsModel()

    /// Opens (or raises) the window, optionally selecting a run or showing a notice.
    static func show(selecting id: UUID? = nil, notice: String? = nil) {
        if let id {
            model.selection = id
        } else if model.selection == nil {
            model.selection = RehearsalStore.shared.entries.first?.id
        }
        model.notice = notice
        if window == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1180, height: 860),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.title = "Rehearsals"
            window.identifier = NSUserInterfaceItemIdentifier("rehearsals")
            window.isReleasedWhenClosed = false
            window.minSize = NSSize(width: 820, height: 560)
            window.contentView = NSHostingView(rootView: RehearsalsView(model: model))
            window.center()
            window.setFrameAutosaveName("Rehearsals")
            self.window = window
        }
        window?.makeKeyAndOrderFront(nil)
        // The prompter overlay never activates Textream, so another app is
        // usually frontmost when a rehearsal ends — don't open behind it.
        window?.orderFrontRegardless()
        NSApp.activate()
        rehearsalLogger.notice("Rehearsals window shown, selection \(model.selection?.uuidString ?? "none", privacy: .public)")
    }
}

@Observable
final class RehearsalsModel {
    var selection: UUID?
    var notice: String?
}

struct RehearsalsView: View {
    @Bindable var model: RehearsalsModel
    private let store = RehearsalStore.shared
    @State private var report: RehearsalReport?

    var body: some View {
        NavigationSplitView {
            List(selection: $model.selection) {
                if let notice = model.notice {
                    noticeRow(notice)
                }
                ForEach(store.entries) { entry in
                    row(entry)
                        .tag(entry.id)
                        .contextMenu {
                            Button("Delete Rehearsal", role: .destructive) { delete(entry.id) }
                        }
                }
            }
            .onDeleteCommand {
                if let id = model.selection { delete(id) }
            }
            .overlay {
                if store.entries.isEmpty && model.notice == nil { emptyState }
            }
            .navigationSplitViewColumnWidth(min: 230, ideal: 280, max: 380)
        } detail: {
            if let report {
                RehearsalReportView(report: report, recording: store.recording(for: report.id))
                    .id(model.selection)
            } else if !store.entries.isEmpty {
                Text("Select a rehearsal")
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: model.selection) {
            report = model.selection.flatMap(store.log(for:)).map(RehearsalReport.init)
        }
    }

    private func row(_ entry: RehearsalStore.Entry) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(entry.title)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
            Text(entry.startedAt.formatted(date: .abbreviated, time: .shortened))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                badge(entry.averageWPM > 0 ? "\(Int(entry.averageWPM.rounded())) wpm" : "– wpm", tint: .accentColor)
                badge(clock(entry.duration), tint: .blue)
                badge("\(Int((entry.accuracy * 100).rounded()))% heard", tint: .green)
            }
        }
        .padding(.vertical, 5)
    }

    private func badge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.12), in: Capsule())
    }

    private func noticeRow(_ notice: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "mic.slash")
                .foregroundStyle(.orange)
            Text(notice)
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button {
                model.notice = nil
            } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
        .padding(10)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .selectionDisabled()
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "chart.xyaxis.line")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.indigo)
            Text("No rehearsals yet")
                .font(.system(size: 14, weight: .semibold))
            Text("Press the chart button next to Play to rehearse your script.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
    }

    private func delete(_ id: UUID) {
        store.delete(id)
        if model.selection == id {
            model.selection = store.entries.first?.id
        }
    }

    private func clock(_ t: Double) -> String {
        let s = max(0, Int(t.rounded()))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
