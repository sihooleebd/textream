import AppKit
import Charts
import PDFKit
import SwiftUI

struct RehearsalReportView: View {
    let report: RehearsalReport
    /// The rehearsal's audio, when it was recorded.
    var recording: URL?
    @State private var player = RehearsalPlayer()

    var body: some View {
        ScrollView { content }
            .background(.background)
            .task(id: report.id) { player.load(recording) }
            .onDisappear { player.stop() }
    }

    var content: some View {
        VStack(alignment: .leading, spacing: 22) {
            header
            stats
            card(title: "Pace", trailing: paceLegend) {
                PaceChart(report: report, player: player)
            }
            if report.slides.count > 1 {
                card(title: "Time per slide", trailing: slidesLegend) {
                    SlideTimesView(slides: report.slides)
                }
            }
            card(title: "Script", trailing: scriptLegend) { script }
        }
        .padding(.horizontal, 28)
        .padding(.top, 36)
        .padding(.bottom, 28)
    }

    // MARK: Header & stats

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(report.title)
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .lineLimit(2)
                Text("Rehearsal · \(report.startedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 16)
            if recording != nil {
                ListenControl(player: player)
            }
        }
    }

    private var stats: some View {
        let longest = report.pauses.map(\.seconds).max()
        return HStack(spacing: 12) {
            stat(report.averageWPM > 0 ? "\(Int(report.averageWPM.rounded()))" : "–",
                 "words / min", icon: "speedometer", tint: .accentColor)
            stat(clock(report.duration), "duration", icon: "clock", tint: .blue)
            stat("\(report.pauses.count)",
                 longest.map { "pauses · longest \(seconds($0))" } ?? "pauses",
                 icon: "pause.circle", tint: .orange)
            stat("\(Int((report.accuracy * 100).rounded()))%",
                 "of script heard · \(report.skipped) not heard · \(report.unclear) unclear",
                 icon: "text.badge.checkmark", tint: .green)
            stat("\(report.adlibs)", "ad-libs", icon: "text.bubble", tint: .purple)
        }
    }

    private func stat(_ value: String, _ label: String, icon: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
            Text(value)
                .font(.system(size: 26, weight: .semibold, design: .rounded))
                .monospacedDigit()
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func card<Content: View, Trailing: View>(
        title: String, trailing: Trailing, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(title).font(.system(size: 15, weight: .semibold))
                Spacer()
                trailing
            }
            content()
        }
        .padding(18)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: Pace chart

    private var paceLegend: some View {
        HStack(spacing: 14) {
            legendSwatch(Color.accentColor, "pace")
            legendSwatch(Color.orange.opacity(0.5), "pause")
        }
    }

    private var slidesLegend: some View {
        let times = report.slides.compactMap(\.seconds)
        return Text(times.isEmpty ? "" : "avg \(clock(times.reduce(0, +) / Double(times.count))) per slide")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
    }

    // MARK: Script review

    private var scriptLegend: some View {
        HStack(spacing: 14) {
            legendSwatch(.red, "not heard")
            legendSwatch(.orange, "unclear")
            legendSwatch(.green, "ad-lib")
            legendSwatch(.secondary, "not reached")
        }
    }

    private var script: some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(report.pages.indices, id: \.self) { index in
                if report.pages.count > 1 {
                    Text("Page \(index + 1)")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)
                }
                FlowLayout {
                    pageContent(report.pages[index])
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func pageContent(_ page: RehearsalReport.Page) -> some View {
        ForEach(Array((page.markers[-1] ?? []).enumerated()), id: \.offset) { _, marker in
            markerChip(marker)
        }
        ForEach(page.words) { word in
            if word.startsParagraph {
                Color.clear.frame(height: 0).layoutValue(key: LineBreak.self, value: true)
            }
            wordView(word)
            ForEach(Array((page.markers[word.id] ?? []).enumerated()), id: \.offset) { _, marker in
                markerChip(marker)
            }
        }
    }

    private func wordView(_ word: RehearsalReport.Word) -> some View {
        let color: Color
        var help = ""
        switch word.status {
        case .read: color = .primary
        case .unclear:
            color = .orange
            help = word.heard.map { "Heard: \($0)" } ?? "Spoken, but not clearly recognized"
        case .skipped:
            color = .red
            help = "Not heard — skipped, or not recognized"
        case .notReached: color = .secondary.opacity(0.55)
        case .cue: color = .secondary
        }
        return Text(word.text)
            .font(.system(size: 15, weight: word.status == .cue ? .regular : .medium))
            .italic(word.status == .cue)
            .foregroundStyle(color)
            .strikethrough(word.status == .skipped, color: .red.opacity(0.7))
            .padding(.horizontal, word.status == .unclear ? 3 : 0)
            .background {
                if word.status == .unclear {
                    RoundedRectangle(cornerRadius: 4).fill(Color.orange.opacity(0.14))
                }
            }
            .help(word.time.map { (help.isEmpty ? "" : "\(help) · ") + clock($0) + (recording != nil ? " · click to listen" : "") } ?? help)
            .onTapGesture {
                if let time = word.time { player.play(from: time - 0.4) }
            }
    }

    @ViewBuilder
    private func markerChip(_ marker: RehearsalReport.Marker) -> some View {
        switch marker {
        case .pause(let s):
            chip(Image(systemName: "pause.fill"), seconds(s), tint: s >= 2 ? .orange : .secondary)
                .help("Paused \(seconds(s))")
        case .adlib(let text):
            chip(Image(systemName: "plus"), text, tint: .green)
                .frame(maxWidth: 280)
                .help("Not in script: \(text)")
        case .cue(let honored, let s):
            chip(Image(systemName: honored ? "checkmark" : "xmark"),
                 honored ? (s.map(seconds) ?? "") : "no pause",
                 tint: honored ? .green : .red)
                .help(honored ? "You paused here as the script asks" : "The script asks for a pause here")
        }
    }

    private func chip(_ icon: Image, _ text: String, tint: Color) -> some View {
        HStack(spacing: 3) {
            icon.font(.system(size: 8, weight: .bold))
            Text(text).lineLimit(1)
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(tint.opacity(0.12), in: Capsule())
    }

    private func legendSwatch(_ color: Color, _ label: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label)
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }


    private func seconds(_ s: Double) -> String { String(format: "%.1fs", s) }
}

// MARK: - Flow layout

private struct LineBreak: LayoutValueKey {
    static let defaultValue = false
}

/// Wraps words and chips like text; a `LineBreak` child starts a paragraph.
private struct FlowLayout: Layout {
    var spacing: CGFloat = 5
    var lineSpacing: CGFloat = 7
    var paragraphSpacing: CGFloat = 12

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 600
        return CGSize(width: width, height: arrange(subviews, width: width).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (index, origin) in arrange(subviews, width: bounds.width).origins.enumerated() {
            subviews[index].place(
                at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                proposal: .unspecified
            )
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> (origins: [CGPoint], height: CGFloat) {
        var origins = [CGPoint](repeating: .zero, count: subviews.count)
        var line: [(index: Int, x: CGFloat, height: CGFloat)] = []
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0
        func finishLine() {
            // Center chips and words vertically on their line.
            for item in line {
                origins[item.index] = CGPoint(x: item.x, y: y + (lineHeight - item.height) / 2)
            }
            if !line.isEmpty { y += lineHeight + lineSpacing }
            line = []
            x = 0
            lineHeight = 0
        }
        for (index, subview) in subviews.enumerated() {
            if subview[LineBreak.self] {
                let hadContent = !line.isEmpty
                finishLine()
                if hadContent { y += paragraphSpacing }
                origins[index] = CGPoint(x: 0, y: y)
                continue
            }
            let size = subview.sizeThatFits(.unspecified)
            let itemWidth = min(size.width, width)
            if x > 0, x + itemWidth > width { finishLine() }
            line.append((index, x, size.height))
            x += itemWidth + spacing
            lineHeight = max(lineHeight, size.height)
        }
        finishLine()
        return (origins, max(0, y - lineSpacing))
    }
}

// MARK: - Listening

private struct ListenControl: View {
    let player: RehearsalPlayer

    var body: some View {
        HStack(spacing: 10) {
            if let time = player.time {
                Text("\(clock(time)) / \(clock(player.duration))")
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Button {
                player.toggle()
            } label: {
                Label(player.isPlaying ? "Pause" : "Listen",
                      systemImage: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.accentColor.opacity(0.15), in: Capsule())
                    .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.plain)
            .disabled(!player.isAvailable)
            .help("Play your rehearsal — or click any word in the script to hear that moment")
        }
    }
}

// MARK: - Pace chart

private struct PaceChart: View {
    let report: RehearsalReport
    let player: RehearsalPlayer
    @State private var selectedTime: Double?

    var body: some View {
        Chart {
            ForEach(report.pauses) { pause in
                RectangleMark(
                    xStart: .value("Pause start", pause.time),
                    xEnd: .value("Pause end", pause.time + pause.seconds)
                )
                .foregroundStyle(Color.orange.opacity(0.16))
            }
            ForEach(report.pace) { point in
                AreaMark(x: .value("Time", point.time), y: .value("WPM", point.wpm))
                    .foregroundStyle(LinearGradient(
                        colors: [Color.accentColor.opacity(0.32), Color.accentColor.opacity(0.02)],
                        startPoint: .top, endPoint: .bottom
                    ))
                    .interpolationMethod(.catmullRom)
                LineMark(x: .value("Time", point.time), y: .value("WPM", point.wpm))
                    .foregroundStyle(Color.accentColor)
                    .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round))
                    .interpolationMethod(.catmullRom)
            }
            if report.averageWPM > 0 {
                RuleMark(y: .value("Average", report.averageWPM))
                    .foregroundStyle(.secondary)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    .annotation(position: .top, alignment: .leading) {
                        Text("avg \(Int(report.averageWPM.rounded()))")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
            }
            if let playhead = player.time {
                RuleMark(x: .value("Playing", playhead))
                    .foregroundStyle(Color.accentColor)
                    .lineStyle(StrokeStyle(lineWidth: 1.5))
            }
            if let time = selectedTime {
                RuleMark(x: .value("Selected", time))
                    .foregroundStyle(.secondary.opacity(0.6))
                    .annotation(
                        position: .top,
                        overflowResolution: .init(x: .fit(to: .chart), y: .disabled)
                    ) { readout(at: time) }
            }
        }
        .chartXSelection(value: $selectedTime)
        .chartXScale(domain: 0...max(report.duration, report.pace.last?.time ?? 1))
        .chartYAxis {
            AxisMarks(position: .leading) { _ in
                AxisGridLine().foregroundStyle(.quaternary)
                AxisValueLabel()
            }
        }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 8)) { value in
                AxisGridLine().foregroundStyle(.quaternary)
                AxisValueLabel {
                    if let t = value.as(Double.self) { Text(clock(t)) }
                }
            }
        }
        .frame(height: 230)
        .overlay {
            if report.pace.isEmpty {
                Text("Not enough speech to chart pace.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func readout(at time: Double) -> some View {
        let wpm = report.pace.min { abs($0.time - time) < abs($1.time - time) }?.wpm
        let said = report.timeline.filter { $0.time > time - 4 && $0.time <= time }.map(\.text)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(clock(time)).monospacedDigit()
                if let wpm { Text("· \(Int(wpm.rounded())) wpm").foregroundStyle(Color.accentColor) }
            }
            .font(.system(size: 11, weight: .semibold))
            if !said.isEmpty {
                Text(said.joined(separator: " "))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: 260, alignment: .leading)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
    }
}

// MARK: - Time per slide

private struct SlideTimesView: View {
    let slides: [RehearsalReport.SlideTiming]
    @State private var thumbnails: [Int: NSImage] = [:]

    var body: some View {
        let times = slides.compactMap(\.seconds)
        let longest = max(1, times.max() ?? 1)
        let average = times.isEmpty ? 0 : times.reduce(0, +) / Double(times.count)
        VStack(spacing: 7) {
            ForEach(slides) { slide in
                HStack(spacing: 10) {
                    if let image = thumbnails[slide.id] {
                        Image(nsImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 48, height: 27)
                            .clipShape(RoundedRectangle(cornerRadius: 3))
                    }
                    Text("\(slide.id)")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 22, alignment: .trailing)
                    Text(slide.preview)
                        .font(.system(size: 12))
                        .lineLimit(1)
                        .frame(width: 230, alignment: .leading)
                    GeometryReader { geo in
                        if let seconds = slide.seconds {
                            Capsule()
                                .fill(seconds > average * 1.5 ? Color.orange : Color.accentColor)
                                .frame(width: max(4, geo.size.width * seconds / longest))
                        } else {
                            Text("not read")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.red)
                        }
                    }
                    .frame(height: 10)
                    Text(slide.seconds.map(clock) ?? "–")
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                        .frame(width: 44, alignment: .trailing)
                }
            }
        }
        .task {
            // Thumbnails when the loaded deck plausibly matches this script.
            guard let deck = SlideDeck.shared.document, deck.pageCount >= slides.count else { return }
            var images: [Int: NSImage] = [:]
            for slide in slides {
                images[slide.id] = deck.page(at: slide.id - 1)?.thumbnail(of: NSSize(width: 96, height: 54), for: .mediaBox)
            }
            thumbnails = images
        }
    }
}

private func clock(_ t: Double) -> String {
    let s = max(0, Int(t.rounded()))
    return String(format: "%d:%02d", s / 60, s % 60)
}
