// Define — a menu bar app that pops up a word's definition right above it, in any app.
// Trigger: double-click a word, or select text and press ⌃⌥D (with nothing selected,
// ⌃⌥D defines the word under the mouse pointer).
import AppKit
import SwiftUI
import Carbon.HIToolbox
import ApplicationServices
import ServiceManagement
import CoreServices
import AVFoundation

// MARK: - Definitions

struct Definition: Identifiable { let id = UUID(); let text: String; let example: String? }
struct Sense: Identifiable { let id = UUID(); let partOfSpeech: String; var definitions: [Definition]; var synonyms: [String] = [] }
struct Entry { let word: String; let phonetic: String?; let senses: [Sense]; let plainText: String?; let source: String }

enum Lookup {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        return URLSession(configuration: config)
    }()

    /// Structured definition from dictionaryapi.dev, falling back to the offline macOS dictionary.
    static func define(_ word: String) async -> Entry? {
        // DEFINE_OFFLINE=1 skips the web lookup, for checking the offline path.
        if ProcessInfo.processInfo.environment["DEFINE_OFFLINE"] == nil, let online = await online(word) { return online }
        return offline(word)
    }

    private static func online(_ word: String) async -> Entry? {
        guard let q = word.lowercased().addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://api.dictionaryapi.dev/api/v2/entries/en/\(q)"),
              let (data, resp) = try? await session.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let first = json.first else { return nil }

        var phonetic = first["phonetic"] as? String
        if phonetic == nil {
            phonetic = json.lazy.compactMap { ($0["phonetics"] as? [[String: Any]])?.lazy.compactMap { $0["text"] as? String }.first }.first
        }

        // Merge meanings across entries by part of speech, keeping the first few definitions of each.
        var senses: [Sense] = []
        for entry in json {
            for meaning in entry["meanings"] as? [[String: Any]] ?? [] {
                let pos = meaning["partOfSpeech"] as? String ?? ""
                let rawDefs = meaning["definitions"] as? [[String: Any]] ?? []
                let defs = rawDefs.compactMap { d -> Definition? in
                    guard let text = d["definition"] as? String else { return nil }
                    return Definition(text: text, example: d["example"] as? String)
                }
                let synonyms = (meaning["synonyms"] as? [String] ?? []) + rawDefs.flatMap { $0["synonyms"] as? [String] ?? [] }
                if let i = senses.firstIndex(where: { $0.partOfSpeech == pos }) {
                    senses[i].definitions += defs
                    senses[i].synonyms += synonyms
                } else {
                    senses.append(Sense(partOfSpeech: pos, definitions: defs, synonyms: synonyms))
                }
            }
        }
        senses = senses.map { s in
            var seen = Set<String>()
            let syns = s.synonyms.filter { $0.lowercased() != word.lowercased() && seen.insert($0.lowercased()).inserted }
            return Sense(partOfSpeech: s.partOfSpeech, definitions: Array(s.definitions.prefix(3)), synonyms: Array(syns.prefix(5)))
        }.filter { !$0.definitions.isEmpty }
        guard !senses.isEmpty else { return nil }
        return Entry(word: first["word"] as? String ?? word, phonetic: phonetic, senses: senses, plainText: nil, source: "dictionaryapi.dev")
    }

    private static let partsOfSpeech = "noun|verb|adjective|adverb|preposition|conjunction|pronoun|exclamation|interjection|determiner|abbreviation|prefix|suffix"

    /// The system dictionary (the one Dictionary.app uses). Works offline. It only hands back flat text
    /// like "word | fəˈnɛtɪk | noun 1 meaning: example | example. 2 … verb …", which is split back into
    /// senses here; if that fails, the raw text is shown instead.
    private static func offline(_ word: String) -> Entry? {
        let range = CFRange(location: 0, length: (word as NSString).length)
        guard let raw = DCSCopyTextDefinition(nil, word as CFString, range)?.takeRetainedValue() as String? else { return nil }
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var phonetic: String?
        let parts = text.components(separatedBy: "|")
        if parts.count >= 3 {
            phonetic = parts[1].trimmingCharacters(in: .whitespaces)
            text = parts.dropFirst(2).joined(separator: "|").trimmingCharacters(in: .whitespaces)
        }
        // Everything after these headings is etymology and derived words.
        for heading in [" PHRASES ", " PHRASAL VERBS ", " DERIVATIVES ", " ORIGIN ", " USAGE "] {
            if let r = text.range(of: heading) { text = String(text[..<r.lowerBound]) }
        }

        var senses: [Sense] = []
        let numberPattern = try! NSRegularExpression(pattern: #"(?:^|\s)(\d{1,2})\s"#)
        let posPattern = try! NSRegularExpression(pattern: #"(?:^|(?<=[.)]\s))(\#(partsOfSpeech))\b"#)
        let ns = text as NSString
        let marks = posPattern.matches(in: text, range: NSRange(location: 0, length: ns.length))
        for (i, m) in marks.enumerated() {
            let end = i + 1 < marks.count ? marks[i + 1].range.location : ns.length
            let pos = ns.substring(with: m.range(at: 1))
            var body = ns.substring(with: NSRange(location: m.range.upperBound, length: end - m.range.upperBound))
            // Inflections such as "(runs) (, running | ˈrəniNG |)" sit before the first meaning.
            body = body.replacingOccurrences(of: #"^\s*(\([^()]*\)\s*)+"#, with: "", options: .regularExpression)
            // Senses are numbered "1 … 2 …"; only cut at the next number in sequence so numbers inside
            // examples ("ran 42 marathons") stay put.
            let bodyNS = body as NSString
            var cuts: [NSRange] = [], next = 1
            for m in numberPattern.matches(in: body, range: NSRange(location: 0, length: bodyNS.length))
            where Int(bodyNS.substring(with: m.range(at: 1))) == next {
                cuts.append(m.range); next += 1
            }
            var numbered: [String] = []
            for (j, cut) in cuts.enumerated() {
                let end = j + 1 < cuts.count ? cuts[j + 1].location : bodyNS.length
                numbered.append(bodyNS.substring(with: NSRange(location: cut.upperBound, length: end - cut.upperBound)))
            }
            if numbered.isEmpty { numbered = [body] }
            numbered = numbered.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            let defs = numbered.prefix(3).compactMap { chunk -> Definition? in
                // Keep the main meaning, not its "•" sub-senses, and drop grammar tags like "[no object]".
                var main = chunk.components(separatedBy: "•")[0]
                main = main.replacingOccurrences(of: #"\[[^\]]*\]\s*"#, with: "", options: .regularExpression)
                let split = main.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                guard let def = split.first, def.count > 1 else { return nil }
                let example = split.count > 1
                    ? split[1].components(separatedBy: " | ")[0].trimmingCharacters(in: CharacterSet(charactersIn: " .:"))
                    : nil
                return Definition(text: def.prefix(1).uppercased() + def.dropFirst() + (def.hasSuffix(".") ? "" : "."),
                                  example: example?.isEmpty == false ? example : nil)
            }
            if !defs.isEmpty { senses.append(Sense(partOfSpeech: pos, definitions: defs)) }
        }
        if senses.isEmpty {
            if text.count > 900 { text = String(text.prefix(900)) + "…" }
            return Entry(word: word, phonetic: phonetic, senses: [], plainText: text, source: "macOS Dictionary")
        }
        return Entry(word: word, phonetic: phonetic, senses: Array(senses.prefix(3)), plainText: nil, source: "macOS Dictionary")
    }
}

// MARK: - Reading text from other apps

struct Capture { let text: String; let rect: CGRect? }   // rect is in Cocoa (bottom-left) screen coordinates

enum TextGrabber {
    private static var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }

    private static func cocoaRect(_ ax: CGRect) -> CGRect? {
        guard ax.width > 0, ax.height > 0, ax.height < 200 else { return nil }
        return CGRect(x: ax.minX, y: primaryHeight - ax.maxY, width: ax.width, height: ax.height)
    }

    private static func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success ? value : nil
    }

    private static func param(_ el: AXUIElement, _ name: String, _ arg: CFTypeRef) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyParameterizedAttributeValue(el, name as CFString, arg, &value) == .success ? value : nil
    }

    private static func bounds(_ el: AXUIElement, _ range: CFTypeRef) -> CGRect? {
        guard let v = param(el, kAXBoundsForRangeParameterizedAttribute, range) else { return nil }
        var r = CGRect.zero
        guard AXValueGetValue(v as! AXValue, .cgRect, &r) else { return nil }
        return cocoaRect(r)
    }

    /// The focused element's selection via Accessibility. Returns "" when the app reports an empty
    /// selection, nil when it doesn't expose one at all.
    static func axSelection() -> Capture? {
        let system = AXUIElementCreateSystemWide()
        guard let focused = attr(system, kAXFocusedUIElementAttribute) else { return nil }
        let el = focused as! AXUIElement
        guard let text = attr(el, kAXSelectedTextAttribute) as? String else { return nil }
        let rect = attr(el, kAXSelectedTextRangeAttribute).flatMap { bounds(el, $0) }
        return Capture(text: text, rect: rect)
    }

    /// Copies the selection with a synthetic ⌘C, then puts the clipboard back the way it was.
    static func clipboardSelection() async -> String? {
        let pb = NSPasteboard.general
        let saved = pb.pasteboardItems?.map { item -> NSPasteboardItem in
            let copy = NSPasteboardItem()
            for type in item.types { if let d = item.data(forType: type) { copy.setData(d, forType: type) } }
            return copy
        } ?? []
        let before = pb.changeCount

        let src = CGEventSource(stateID: .privateState)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: down)
            e?.flags = .maskCommand
            e?.post(tap: .cghidEventTap)
        }
        for _ in 0..<20 where pb.changeCount == before {
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        guard pb.changeCount != before else { return nil }
        let text = pb.string(forType: .string)
        pb.clearContents()
        if !saved.isEmpty { pb.writeObjects(saved) }
        return text
    }

    /// The word under the mouse pointer, read through Accessibility.
    static func wordUnderMouse() -> Capture? {
        let m = NSEvent.mouseLocation
        var point = CGPoint(x: m.x, y: primaryHeight - m.y)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
              let el = hit,
              let pointValue = AXValueCreate(.cgPoint, &point),
              let rangeValue = param(el, kAXRangeForPositionParameterizedAttribute, pointValue) else { return nil }
        var hitRange = CFRange()
        guard AXValueGetValue(rangeValue as! AXValue, .cfRange, &hitRange), hitRange.location >= 0 else { return nil }

        let total = (attr(el, kAXNumberOfCharactersAttribute) as? Int) ?? (hitRange.location + 40)
        let start = max(0, hitRange.location - 40)
        var window = CFRange(location: start, length: min(80, total - start))
        guard window.length > 0, let windowValue = AXValueCreate(.cfRange, &window),
              let chunk = param(el, kAXStringForRangeParameterizedAttribute, windowValue) as? String else { return nil }

        let ns = chunk as NSString
        let isWordChar: (Int) -> Bool = { i in
            guard i >= 0, i < ns.length, let s = UnicodeScalar(ns.character(at: i)) else { return false }
            return CharacterSet.letters.contains(s) || s == "'" || s == "’" || s == "-"
        }
        let at = hitRange.location - start
        guard isWordChar(at) else { return nil }
        var lo = at, hi = at
        while isWordChar(lo - 1) { lo -= 1 }
        while isWordChar(hi + 1) { hi += 1 }
        let word = ns.substring(with: NSRange(location: lo, length: hi - lo + 1))
        var wordRange = CFRange(location: start + lo, length: hi - lo + 1)
        let rect = AXValueCreate(.cfRange, &wordRange).flatMap { bounds(el, $0) }
        return Capture(text: word, rect: rect)
    }
}

// MARK: - Popup

enum PopupState { case loading(String), found(Entry), notFound(String), message(String) }

let synth = AVSpeechSynthesizer()

struct PopupBody: View {
    let state: PopupState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch state {
            case .loading(let word):
                HStack(spacing: 10) {
                    title(word)
                    ProgressView().controlSize(.small)
                }
            case .notFound(let word):
                title(word)
                Text("No definition found.").font(.system(size: 13)).foregroundStyle(.secondary).padding(.top, 4)
                footer(word: word, source: nil)
            case .message(let text):
                Label(text, systemImage: "text.magnifyingglass").font(.system(size: 13)).foregroundStyle(.secondary)
            case .found(let entry):
                header(entry).padding(.bottom, 12)
                if let plain = entry.plainText {
                    Text(plain).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(Array(entry.senses.enumerated()), id: \.element.id) { i, sense in
                    if i > 0 { Divider().padding(.vertical, 12) }
                    senseView(sense)
                }
                footer(word: entry.word, source: entry.source)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private func title(_ word: String) -> some View {
        Text(word).font(.system(size: 24, weight: .bold, design: .serif))
    }

    private func header(_ entry: Entry) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                title(entry.word)
                if let p = entry.phonetic?.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")), !p.isEmpty {
                    Text("/\(p)/").font(.system(size: 12.5)).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            Button {
                synth.stopSpeaking(at: .immediate)
                let u = AVSpeechUtterance(string: entry.word)
                u.voice = AVSpeechSynthesisVoice(language: "en-US")
                synth.speak(u)
            } label: {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.system(size: 12))
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(Color.primary.opacity(0.08)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain).foregroundStyle(.secondary).help("Pronounce")
        }
    }

    private func senseView(_ sense: Sense) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            PartOfSpeechTag(name: sense.partOfSpeech)
            ForEach(Array(sense.definitions.enumerated()), id: \.element.id) { i, def in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if sense.definitions.count > 1 {
                        Text("\(i + 1)").font(.system(size: 11, weight: .bold, design: .rounded))
                            .foregroundStyle(.tertiary).frame(width: 10, alignment: .trailing)
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text(def.text).font(.system(size: 13.5, weight: .semibold))
                            .fixedSize(horizontal: false, vertical: true)
                        if let ex = def.example {
                            // Example sentence, set off by a thin bar like a pull quote.
                            Text(ex).font(.system(size: 12.5)).italic().foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.leading, 10)
                                .overlay(alignment: .leading) {
                                    Capsule().fill(PartOfSpeechTag.color(sense.partOfSpeech).opacity(0.55)).frame(width: 2.5)
                                }
                        }
                    }
                }
            }
            if !sense.synonyms.isEmpty {
                FlowLayout(spacing: 5) {
                    Text("Similar").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary).padding(.vertical, 3)
                    ForEach(sense.synonyms, id: \.self) { syn in
                        Button(syn) { Popup.shared.define(syn) }.buttonStyle(ChipStyle()).help("Define “\(syn)”")
                    }
                }
                .padding(.top, 2)
            }
        }
    }

    private func footer(word: String, source: String?) -> some View {
        VStack(spacing: 10) {
            Divider()
            HStack {
                Button {
                    let q = word.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? word
                    if let url = URL(string: "dict://\(q)") { NSWorkspace.shared.open(url) }
                    Popup.shared.close()
                } label: {
                    HStack(spacing: 3) {
                        Text("More in Dictionary")
                        Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .semibold))
                    }
                    .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.plain).foregroundStyle(Color.accentColor)
                Spacer()
                if let source { Text(source).font(.system(size: 10)).foregroundStyle(.tertiary) }
            }
        }
        .padding(.top, 12)
    }
}

struct PartOfSpeechTag: View {
    let name: String

    static func color(_ pos: String) -> Color {
        switch pos.lowercased() {
        case "noun": return .blue
        case "verb": return .green
        case "adjective": return .orange
        case "adverb": return .purple
        default: return .gray
        }
    }

    var body: some View {
        Text(name.lowercased())
            .font(.system(size: 11, weight: .semibold)).italic()
            .foregroundStyle(Self.color(name))
            .padding(.horizontal, 8).padding(.vertical, 2.5)
            .background(Capsule().fill(Self.color(name).opacity(0.15)))
    }
}

struct ChipStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11.5))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(Color.primary.opacity(configuration.isPressed ? 0.16 : 0.07)))
            .contentShape(Capsule())
    }
}

/// Lays children out left to right, wrapping onto new rows.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    private func rows(_ maxWidth: CGFloat, _ subviews: Subviews) -> [(CGPoint, CGSize)] {
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        return subviews.map { view in
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            defer { x += size.width + spacing; rowHeight = max(rowHeight, size.height) }
            return (CGPoint(x: x, y: y), size)
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let placed = rows(proposal.width ?? .infinity, subviews)
        return CGSize(width: placed.map { $0.0.x + $0.1.width }.max() ?? 0,
                      height: placed.map { $0.0.y + $0.1.height }.max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, (origin, size)) in zip(subviews, rows(bounds.width, subviews)) {
            view.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: ProposedViewSize(size))
        }
    }
}

final class PopupPanel: NSPanel {
    override var canBecomeKey: Bool { false }
}

final class Popup {
    static let shared = Popup()
    private let width: CGFloat = 360, maxHeight: CGFloat = 440, radius: CGFloat = 14
    private var panel: PopupPanel?
    private var monitors: [Any] = []
    private var anchor: CGRect = .zero
    private(set) var generation = 0

    func show(_ state: PopupState, at anchor: CGRect? = nil) {
        if let anchor { self.anchor = anchor }
        let body = PopupBody(state: state)
        let natural = NSHostingView(rootView: body.frame(width: width)).fittingSize.height
        let border = RoundedRectangle(cornerRadius: radius).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
        let root: AnyView = natural > maxHeight
            ? AnyView(ScrollView { body }.frame(width: width, height: maxHeight).overlay(border))
            : AnyView(body.frame(width: width).overlay(border))
        let size = NSSize(width: width, height: min(natural, maxHeight))

        let panel = self.panel ?? makePanel()
        let effect = panel.contentView as! NSVisualEffectView
        effect.subviews.forEach { $0.removeFromSuperview() }
        panel.setFrame(placement(for: size), display: false)
        let hosting = NSHostingView(rootView: root)
        hosting.frame = effect.bounds
        hosting.autoresizingMask = [.width, .height]
        effect.addSubview(hosting)
        panel.display()
        panel.orderFrontRegardless()
        if self.panel == nil { self.panel = panel; installMonitors() }
    }

    /// Centered above the word; flipped below it if there's no room, and kept on screen.
    private func placement(for size: NSSize) -> NSRect {
        let screen = NSScreen.screens.first { $0.frame.contains(CGPoint(x: anchor.midX, y: anchor.midY)) } ?? NSScreen.main!
        let vis = screen.visibleFrame, gap: CGFloat = 8
        var x = anchor.midX - size.width / 2
        var y = anchor.maxY + gap
        if y + size.height > vis.maxY { y = anchor.minY - gap - size.height }
        x = min(max(x, vis.minX + 6), vis.maxX - size.width - 6)
        y = min(max(y, vis.minY + 6), vis.maxY - size.height - 6)
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    private func makePanel() -> PopupPanel {
        let p = PopupPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .popUpMenu
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        let r = radius
        let mask = NSImage(size: NSSize(width: r * 2 + 1, height: r * 2 + 1), flipped: false) { rect in
            NSColor.black.set(); NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill(); return true
        }
        mask.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
        mask.resizingMode = .stretch
        effect.maskImage = mask
        p.contentView = effect
        return p
    }

    private func installMonitors() {
        // Any click, keypress or scroll elsewhere dismisses the popup.
        let outside: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]
        if let m = NSEvent.addGlobalMonitorForEvents(matching: outside, handler: { [weak self] _ in self?.close() }) {
            monitors.append(m)
        }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] e in
            if e.keyCode == UInt16(kVK_Escape) { self?.close(); return nil }
            return e
        }) { monitors.append(m) }
    }

    var isVisible: Bool { panel != nil }

    func close() {
        generation += 1
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        panel?.orderOut(nil)
        panel = nil
    }

    /// Starts a fresh lookup, dismissing any popup already showing.
    func beginLookup() -> Int { close(); return generation }

    /// Shows a spinner for `word`, then its definition. Leaving out `anchor` keeps the popup
    /// where it is (used when clicking a synonym).
    func define(_ word: String, at anchor: CGRect? = nil) {
        generation += 1
        let token = generation
        show(.loading(word), at: anchor)
        Task { @MainActor in
            let entry = await Lookup.define(word)
            guard token == self.generation, self.isVisible else { return }
            self.show(entry.map(PopupState.found) ?? .notFound(word))
        }
    }
}

// MARK: - App

let hotKeyLabel = "⌃⌥D"

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    static var shared: AppDelegate!
    private var statusItem: NSStatusItem!
    private var hotKeyRef: EventHotKeyRef?
    private var clickMonitor: Any?

    private var doubleClickEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "doubleClick") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "doubleClick"); updateClickMonitor() }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        AppDelegate.shared = self
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "character.book.closed", accessibilityDescription: "Define")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        registerHotKey()
        updateClickMonitor()
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        AXIsProcessTrustedWithOptions(opts)

        // `Define --demo <word>` shows a popup mid-screen, for checking the layout without a selection.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--demo"), i + 1 < args.count {
            let f = NSScreen.main!.frame
            Popup.shared.define(args[i + 1], at: CGRect(x: f.midX, y: f.midY, width: 0, height: 20))
        }
    }

    // Rebuilt each time it opens so toggles and the permission line stay current.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let lookup = NSMenuItem(title: "Look Up Selection", action: #selector(lookupFromMenu), keyEquivalent: "d")
        lookup.keyEquivalentModifierMask = [.control, .option]
        menu.addItem(lookup)
        menu.addItem(.separator())

        let dbl = NSMenuItem(title: "Define on Double-Click", action: #selector(toggleDoubleClick), keyEquivalent: "")
        dbl.state = doubleClickEnabled ? .on : .off
        menu.addItem(dbl)
        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        if !AXIsProcessTrusted() {
            menu.addItem(.separator())
            menu.addItem(NSMenuItem(title: "⚠︎ Grant Accessibility Access…", action: #selector(openAccessibility), keyEquivalent: ""))
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Define", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        menu.items.forEach { if $0.action != #selector(NSApplication.terminate(_:)) { $0.target = self } }
    }

    @objc private func lookupFromMenu() {
        // Let the menu close and focus return to the previous app first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self.trigger(fromDoubleClick: false) }
    }
    @objc private func toggleDoubleClick() { doubleClickEnabled.toggle() }
    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            NSAlert(error: error).runModal()
        }
    }
    @objc private func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    private func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { AppDelegate.shared.trigger(fromDoubleClick: false) }
            return noErr
        }, 1, &spec, nil, nil)
        let id = EventHotKeyID(signature: OSType(0x4446_4E31), id: 1)   // 'DFN1'
        RegisterEventHotKey(UInt32(kVK_ANSI_D), UInt32(controlKey | optionKey), id, GetApplicationEventTarget(), 0, &hotKeyRef)
    }

    private func updateClickMonitor() {
        if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
        guard doubleClickEnabled else { return }
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] e in
            guard e.clickCount == 2 else { return }
            // Give the app a moment to finish selecting the word.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { self?.trigger(fromDoubleClick: true) }
        }
    }

    func trigger(fromDoubleClick: Bool) {
        let token = Popup.shared.beginLookup()
        Task { @MainActor in
            guard let capture = await self.capture(fromDoubleClick: fromDoubleClick) else {
                if !fromDoubleClick {
                    Popup.shared.show(.message(AXIsProcessTrusted()
                        ? "Select a word first, or point at one and press \(hotKeyLabel)."
                        : "Define needs Accessibility access — use the menu bar icon to grant it."),
                        at: self.mouseAnchor())
                }
                return
            }
            guard token == Popup.shared.generation else { return }
            Popup.shared.define(capture.text, at: capture.rect ?? self.mouseAnchor())
        }
    }

    private func mouseAnchor() -> CGRect {
        let m = NSEvent.mouseLocation
        return CGRect(x: m.x, y: m.y - 10, width: 0, height: 20)
    }

    /// Finds what to define: the selection (via Accessibility, else the clipboard trick), else the
    /// word under the mouse. Double-clicks only accept a single word so ordinary clicking stays quiet.
    private func capture(fromDoubleClick: Bool) async -> Capture? {
        let front = NSWorkspace.shared.frontmostApplication
        if front?.bundleIdentifier == Bundle.main.bundleIdentifier { return nil }
        if fromDoubleClick && front?.bundleIdentifier == "com.apple.finder" { return nil }

        var result: Capture?
        if let ax = TextGrabber.axSelection() {
            result = ax
        } else if let copied = await TextGrabber.clipboardSelection() {
            result = Capture(text: copied, rect: nil)
        }
        if let r = result, let text = clean(r.text, singleWord: fromDoubleClick) {
            return Capture(text: text, rect: r.rect)
        }
        if !fromDoubleClick, let hover = TextGrabber.wordUnderMouse(), let text = clean(hover.text, singleWord: true) {
            return Capture(text: text, rect: hover.rect)
        }
        return nil
    }

    private func clean(_ raw: String, singleWord: Bool) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters).union(.symbols))
            .replacingOccurrences(of: "’", with: "'")
        let words = trimmed.split(whereSeparator: \.isWhitespace)
        guard !trimmed.isEmpty, trimmed.count <= 60, words.count <= (singleWord ? 1 : 4),
              trimmed.contains(where: \.isLetter) else { return nil }
        if singleWord && !trimmed.allSatisfy({ $0.isLetter || $0 == "'" || $0 == "-" }) { return nil }
        return words.joined(separator: " ")
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
