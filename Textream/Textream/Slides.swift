import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// The imported slide deck (a PDF exported from Keynote, PowerPoint or
/// Google Slides), kept in Application Support so it survives restarts.
@Observable
final class SlideDeck {
    static let shared = SlideDeck()

    private(set) var document: PDFDocument?
    private(set) var name: String = ""
    /// Manual correction from ← / → in the slides window.
    var offset = 0

    private let storedURL: URL = {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let folder = support.appendingPathComponent("Slides", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("deck.pdf")
    }()

    private init() {
        document = PDFDocument(url: storedURL)
        name = UserDefaults.standard.string(forKey: "slideDeckName") ?? ""
    }

    var slideCount: Int { document?.pageCount ?? 0 }

    @discardableResult
    func load(from url: URL) -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { return false }
        return load(data: data, name: url.deletingPathExtension().lastPathComponent)
    }

    /// Loads a PDF's bytes (from a file, or from inside a .textreamx).
    @discardableResult
    func load(data: Data, name: String) -> Bool {
        guard PDFDocument(data: data) != nil,
              (try? data.write(to: storedURL, options: .atomic)) != nil,
              let copy = PDFDocument(url: storedURL) else { return false }
        document = copy
        self.name = name
        offset = 0
        UserDefaults.standard.set(name, forKey: "slideDeckName")
        return true
    }

    /// The deck's original PDF bytes, for saving into a .textreamx.
    var pdfData: Data? {
        document == nil ? nil : try? Data(contentsOf: storedURL)
    }

    func remove() {
        try? FileManager.default.removeItem(at: storedURL)
        document = nil
        name = ""
        UserDefaults.standard.removeObject(forKey: "slideDeckName")
        SlidesWindow.close()
    }

    /// Asks for a PDF and loads it.
    func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.message = "Choose your slides as a PDF (export from Keynote, PowerPoint or Google Slides)."
        guard panel.runModal() == .OK, let url = panel.url, load(from: url) else { return }
        SlidesWindow.show(activate: true)
    }
}

/// A window showing the current slide; drag it to a projector and go full
/// screen. It follows the teleprompter on its own.
enum SlidesWindow {
    private static var window: NSWindow?
    private static var keyMonitor: Any?

    static func show(activate: Bool) {
        guard SlideDeck.shared.document != nil else { return }
        if window == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 960, height: 600),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.title = "Slides"
            window.identifier = NSUserInterfaceItemIdentifier("slides")
            window.titlebarAppearsTransparent = true
            window.backgroundColor = .black
            window.isReleasedWhenClosed = false
            window.collectionBehavior = [.fullScreenPrimary]
            window.contentView = NSHostingView(rootView: SlidesView(
                deck: SlideDeck.shared,
                service: TextreamService.shared,
                recognizer: TextreamService.shared.overlayController.speechRecognizer
            ))
            window.center()
            window.setFrameAutosaveName("Slides")
            // ← / → correct the slide by hand.
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard event.window === window else { return event }
                switch event.keyCode {
                case 123, 126: SlideDeck.shared.offset -= 1; return nil   // ← ↑
                case 124, 125, 49: SlideDeck.shared.offset += 1; return nil // → ↓ space
                default: return event
                }
            }
            self.window = window
        }
        if activate {
            window?.makeKeyAndOrderFront(nil)
            NSApp.activate()
        } else {
            window?.orderFront(nil)
        }
    }

    static func close() {
        window?.close()
    }
}

struct SlidesView: View {
    let deck: SlideDeck
    @ObservedObject var service: TextreamService
    let recognizer: SpeechRecognizer
    @State private var showsHint = true

    private var index: Int {
        let synced = SlideSync.slideIndex(
            pages: service.pages,
            pageIndex: service.currentPageIndex,
            charOffset: recognizer.recognizedCharCount
        )
        return max(0, min(deck.slideCount - 1, synced + deck.offset))
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black
            if let document = deck.document {
                PDFSlideView(document: document, index: index)
            }
            if showsHint {
                Text("Slide \(index + 1) of \(deck.slideCount)  ·  follows your reading  ·  ← → adjust  ·  ⌃⌘F full screen")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.8))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.55), in: Capsule())
                    .padding(.bottom, 14)
                    .transition(.opacity)
            }
        }
        .ignoresSafeArea()
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.25)) { showsHint = hovering }
        }
        .task {
            // Keep the projector clean: the hint fades unless you hover.
            try? await Task.sleep(for: .seconds(4))
            withAnimation(.easeInOut(duration: 0.4)) { showsHint = false }
        }
    }
}

/// PDFKit renders each slide crisply at any size, including full screen.
private struct PDFSlideView: NSViewRepresentable {
    let document: PDFDocument
    let index: Int

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.displayMode = .singlePage
        view.displaysPageBreaks = false
        view.pageShadowsEnabled = false
        view.autoScales = true
        view.backgroundColor = .black
        view.document = document
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        if view.document !== document { view.document = document }
        if let page = document.page(at: index), view.currentPage !== page {
            view.go(to: page)
        }
        view.autoScales = true
    }
}
