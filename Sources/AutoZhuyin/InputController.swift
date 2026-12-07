import Carbon
import Cocoa
import InputMethodKit
import AutoZhuyinCore

/// Resources shared by every client connection.
enum Shared {
    static var server: IMKServer!
    static var candidates: IMKCandidates!

    static let learnedKey = "LearnedPreferences"

    /// ~/Library/Application Support/AutoZhuyin (user phrases, picked-candidate history).
    static let supportDir: URL? = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
        .appendingPathComponent("AutoZhuyin")

    static let classifier: Classifier = {
        let bundle = Bundle.main
        let start = Date()
        let lexicon = Lexicon()
        if let url = bundle.url(forResource: "lexicon", withExtension: "txt"),
           let data = try? Data(contentsOf: url) {
            lexicon.load(data: data)
        }
        if let url = bundle.url(forResource: "emoji", withExtension: "txt"),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            lexicon.loadEmoji(text)
        }
        loadUserPhrases(into: lexicon)
        let english = EnglishModel(commonWordsURL: bundle.url(forResource: "english-common", withExtension: "txt"),
                                   dictionaryURL: bundle.url(forResource: "english-dict", withExtension: "txt"),
                                   bigramURL: bundle.url(forResource: "english-bigram", withExtension: "json"))
        let saved = UserDefaults.standard.dictionary(forKey: learnedKey) as? [String: Int] ?? [:]
        let learned = LearnedPreferences(weights: saved) { weights in
            UserDefaults.standard.set(weights, forKey: learnedKey)
        }
        let historyFile = supportDir?.appendingPathComponent("user-history.json")
        let history = UserHistory(data: historyFile.map(UserHistory.load(from:)) ?? [:]) { data in
            guard let url = historyFile, let json = try? JSONEncoder().encode(data) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? json.write(to: url, options: .atomic)
        }
        let trained = Features.loadWeights(from: bundle.url(forResource: "classifier-weights", withExtension: "json"))
        NSLog("AutoZhuyin: data loaded in %.0f ms", Date().timeIntervalSince(start) * 1000)
        // Only needed for untoned syllables; build it off the startup path.
        DispatchQueue.global(qos: .utility).async { lexicon.prepareTonelessIndex() }
        return Classifier(lexicon: lexicon, english: english, learned: learned, weights: trained, history: history)
    }()

    /// 要打聲調才出字 (on unless turned off): untoned syllables stay as Bopomofo, and symbols
    /// typed over one correct it.
    static var requireTones: Bool {
        get { UserDefaults.standard.object(forKey: "RequireTones") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "RequireTones") }
    }

    /// 候選字顯示符號與 emoji (on unless turned off).
    static var showEmoji: Bool {
        get { UserDefaults.standard.object(forKey: "ShowEmoji") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "ShowEmoji") }
    }

    /// Optional user phrases: ~/Library/Application Support/AutoZhuyin/user-phrases.txt
    /// (edited with "編輯自訂詞…" or by hand).
    private static var userPhrasesDate: Date?

    private static func loadUserPhrases(into lexicon: Lexicon) {
        guard let url = PhraseEditor.fileURL else { return }
        userPhrasesDate = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        lexicon.setUserPhrases((try? String(contentsOf: url, encoding: .utf8)) ?? "")
        AI.reranker.clearCache()
    }

    /// Reloads user-phrases.txt if it changed since it was read.
    static func reloadUserPhrasesIfChanged() {
        guard let url = PhraseEditor.fileURL else { return }
        let date = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        if date != userPhrasesDate { loadUserPhrases(into: classifier.lexicon) }
    }

    /// The phrase editor announces each save; hand edits are noticed on the next activation.
    static func watchUserPhrases() {
        DistributedNotificationCenter.default().addObserver(
            forName: PhraseEditor.changedNotification, object: nil, queue: .main) { _ in
            loadUserPhrases(into: classifier.lexicon)
        }
        // "學到的詞" forgot something: read the picks again.
        DistributedNotificationCenter.default().addObserver(
            forName: LearnedWordsController.changedNotification, object: nil, queue: .main) { _ in
            guard let url = LearnedWordsController.fileURL else { return }
            classifier.history.replace(UserHistory.load(from: url))
        }
    }
}

@objc(AutoZhuyinInputController)
final class InputController: IMKInputController {
    private lazy var engine: CompositionEngine = {
        let e = CompositionEngine(classifier: Shared.classifier)
        e.reranker = AI.reranker
        return e
    }()
    private var shiftTap = ShiftTapDetector()
    /// The controller of the focused text field, redrawn when a background rerank finishes.
    private static weak var active: InputController?
    /// The first activation picks the starting mode for this app (see `englishFirstApps`);
    /// after that the mode is whatever the user last chose here.
    private var startingModeChosen = false

    /// Terminals start in English mode: commands and paths are English, and a Shift tap
    /// still switches to 中英自動 for the odd Chinese text.
    private static let englishFirstApps: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty", "org.alacritty", "io.alacritty", "com.github.wez.wezterm",
        "co.zeit.hyper", "org.tabby", "dev.commandline.waveterm",
    ]

    // MARK: - Key events

    override func recognizedEvents(_ sender: Any!) -> Int {
        Int(NSEvent.EventTypeMask.keyDown.rawValue | NSEvent.EventTypeMask.flagsChanged.rawValue)
    }

    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let event, let client = sender as? IMKTextInput else { return false }

        // Shift pressed and released alone: next word is English (or flip the current one).
        if event.type == .flagsChanged {
            let flags = event.modifierFlags
            let tapped = shiftTap.modifiersChanged(
                shift: flags.contains(.shift),
                otherModifiers: !flags.intersection([.command, .control, .option, .function]).isEmpty,
                time: event.timestamp)
            if tapped {
                let idle = engine.keys.isEmpty && engine.pendingPunctuation == nil
                _ = engine.handle(.shiftTap)
                updateComposition(client)
                // English mode on/off: show 中 / A by the cursor.
                if idle { ModeIndicator.show(english: engine.isEnglishMode, client: client) }
            }
            return false
        }
        guard event.type == .keyDown else { return false }
        shiftTap.keyPressed()
        engine.requireTones = Shared.requireTones   // read each key, so the menu applies to every app at once
        engine.showEmoji = Shared.showEmoji

        // Ctrl + ; ' , . / → full-width ；、，。？
        if event.modifierFlags.intersection([.command, .control, .option]) == .control,
           let c = event.charactersIgnoringModifiers?.first, let r = engine.handleControl(c) {
            if let text = r.commit { commit(text, to: client) }
            updateComposition(client)
            return true
        }

        // Shortcuts (⌘C, ⌃A, ⌥…) go to the app; commit any composition first.
        if !event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            commit(engine.commitAll(), to: client)
            return false
        }

        // While the candidate panel is up, let it handle navigation keys itself.
        if engine.isShowingCandidates, [125, 126, 123, 124, 116, 121, 36, 76].contains(event.keyCode) {
            Shared.candidates.interpretKeyEvents([event])
            return true
        }

        guard let key = keyInput(for: event) else {
            engine.forgetLastCommit()
            return false
        }
        // Other function keys (forward Delete, Home, End, Page Up/Down, Help/Insert, F1–F19;
        // the arrows were mapped above) come as private-use characters U+F700–U+F8FF: not
        // text. Send the composition, then let the app have the key.
        if case .character(let c) = key, let s = c.unicodeScalars.first, (0xF700...0xF8FF).contains(s.value) {
            commit(engine.commitAll(), to: client)
            updateComposition(client)
            return false
        }
        // Tab right after a commit: retype it in the other mode, if it is still before the caret.
        if key == .tab, let old = engine.flippableText,
           let range = range(of: old, beforeCaretIn: client), let text = engine.flipLastCommit() {
            client.insertText(text, replacementRange: range)
            return true
        }
        // A new composition: what the app has before the caret is the context (the user may
        // have clicked elsewhere or paused since our last commit).
        if case .character = key, engine.markedPieces.isEmpty, let before = textBeforeCaret(in: client) {
            engine.setTextBeforeCaret(before)
        }
        let result = engine.handle(key)
        if let text = result.commit { commit(text, to: client) }
        updateComposition(client)
        return result.handled
    }

    /// Up to 20 UTF-16 units before the caret (or the selection); nil if the app doesn't say.
    private func textBeforeCaret(in client: IMKTextInput) -> String? {
        let caret = client.selectedRange()
        guard caret.location != NSNotFound, caret.location > 0 else { return nil }
        let start = max(0, caret.location - 20)
        return client.attributedSubstring(from: NSRange(location: start, length: caret.location - start))?.string
    }

    private func keyInput(for event: NSEvent) -> KeyInput? {
        switch event.keyCode {
        case 51: return .backspace
        case 36, 76: return .enter
        case 53: return .escape
        case 48: return .tab
        case 125: return .down
        case 126: return .up
        case 123: return .left
        case 124: return .right
        default:
            guard let c = event.characters?.first, !c.isNewline else { return nil }
            // Caps Lock without Shift: treat as lowercase so Zhuyin still works.
            if event.modifierFlags.contains(.capsLock) && !event.modifierFlags.contains(.shift) {
                return .character(Character(c.lowercased()))
            }
            return .character(c)
        }
    }

    // MARK: - Client updates

    private func commit(_ text: String, to client: IMKTextInput) {
        guard !text.isEmpty else { return }
        client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    /// Where `text` is, right before the caret with nothing selected; nil if it isn't there
    /// (the caret moved, or the app doesn't report its text).
    private func range(of text: String, beforeCaretIn client: IMKTextInput) -> NSRange? {
        let caret = client.selectedRange()
        let n = text.utf16.count
        guard caret.location != NSNotFound, caret.length == 0, caret.location >= n else { return nil }
        let range = NSRange(location: caret.location - n, length: n)
        return client.attributedSubstring(from: range)?.string == text ? range : nil
    }

    private func updateComposition(_ client: IMKTextInput) {
        // Each segment is underlined; literal (English) segments are blue as a hint.
        let marked = NSMutableAttributedString()
        for piece in engine.markedPieces {
            marked.append(NSAttributedString(string: piece.text, attributes: [
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .foregroundColor: piece.mode == .literal ? NSColor.systemBlue : NSColor.textColor,
            ]))
        }
        let text = marked.string
        // Caret at the candidate cursor (UTF-16 offset of the first `cursorOffset` characters).
        let caret = String(text.prefix(engine.cursorOffset)).utf16.count
        client.setMarkedText(marked,
                             selectionRange: NSRange(location: caret, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))

        if engine.isShowingCandidates {
            Shared.candidates.update()
            Shared.candidates.show(kIMKLocateCandidatesBelowHint)
        } else {
            Shared.candidates.hide()
        }
    }

    /// The 高品質 model finished in the background: show its result (not while choosing a
    /// candidate, which would move the list).
    static func refreshActive() {
        guard let controller = active, !controller.engine.keys.isEmpty, !controller.engine.isShowingCandidates,
              let client = controller.client() else { return }
        controller.updateComposition(client)
    }

    override func commitComposition(_ sender: Any!) {
        guard let client = sender as? IMKTextInput else { return }
        commit(engine.commitAll(), to: client)
        Shared.candidates.hide()
    }

    override func activateServer(_ sender: Any!) {
        super.activateServer(sender)
        InputController.active = self
        Shared.reloadUserPhrasesIfChanged()
        if !startingModeChosen, let client = sender as? IMKTextInput {
            startingModeChosen = true
            if let app = client.bundleIdentifier(), InputController.englishFirstApps.contains(app) {
                engine.setEnglishMode(true)
                ModeIndicator.show(english: true, client: client)
            }
        }
    }

    override func deactivateServer(_ sender: Any!) {
        commitComposition(sender)
        super.deactivateServer(sender)
    }

    // MARK: - Candidate panel

    override func candidates(_ sender: Any!) -> [Any]! {
        engine.candidates.map(\.text)
    }

    override func candidateSelectionChanged(_ candidateString: NSAttributedString!) {
        if let s = candidateString?.string, let i = engine.candidates.firstIndex(where: { $0.text == s }) {
            engine.candidateIndex = i
        }
    }

    override func candidateSelected(_ candidateString: NSAttributedString!) {
        guard let s = candidateString?.string,
              let i = engine.candidates.firstIndex(where: { $0.text == s }) else { return }
        let text = engine.selectCandidate(i)
        if let client = client() {
            if let text { commit(text, to: client) }
            updateComposition(client)
        }
    }

    // MARK: - Menu

    override func menu() -> NSMenu! {
        let menu = NSMenu()
        let english = menu.addItem(withTitle: "英文模式（單按 Shift）", action: #selector(toggleEnglish(_:)), keyEquivalent: "")
        english.state = engine.isEnglishMode ? .on : .off
        menu.addItem(.separator())
        let modes: [(Reranker.Mode, String, Selector)] = [
            (.off, "AI 選字：關閉", #selector(aiOff(_:))),
            (.saver, "AI 選字：省電", #selector(aiSaver(_:))),
            (.standard, "AI 選字：標準", #selector(aiStandard(_:))),
            (.quality, "AI 選字：高品質", #selector(aiQuality(_:))),
        ]
        for (mode, title, action) in modes {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.state = AI.reranker.mode == mode ? .on : .off
        }
        let (largeTitle, largeAction): (String, Selector?) = switch LargeModel.state {
        case .notInstalled: ("下載高品質模型（\(LargeModel.sizeText)）", #selector(downloadLargeModel(_:)))
        case .downloading(let f): ("高品質模型下載中 \(Int(f * 100))%（點一下取消）", #selector(cancelLargeModel(_:)))
        case .installed: ("移除高品質模型（\(LargeModel.sizeText)）", #selector(removeLargeModel(_:)))
        case .failed(let why): ("\(why)（點一下重試）", #selector(downloadLargeModel(_:)))
        }
        menu.addItem(withTitle: largeTitle, action: largeAction, keyEquivalent: "")
        let pause = menu.addItem(withTitle: "系統忙碌時自動暫停 AI", action: #selector(toggleAutoPause(_:)), keyEquivalent: "")
        pause.state = AI.autoPause ? .on : .off
        let status = menu.addItem(withTitle: AI.statusText, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(.separator())
        let tones = menu.addItem(withTitle: "要打聲調才出字", action: #selector(toggleRequireTones(_:)), keyEquivalent: "")
        tones.state = Shared.requireTones ? .on : .off
        let emoji = menu.addItem(withTitle: "候選字顯示符號與 emoji", action: #selector(toggleShowEmoji(_:)), keyEquivalent: "")
        emoji.state = Shared.showEmoji ? .on : .off
        menu.addItem(withTitle: "編輯自訂詞…", action: #selector(editPhrases(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "清除學習紀錄", action: #selector(clearLearned(_:)), keyEquivalent: "")
        return menu
    }

    @objc private func toggleEnglish(_ sender: Any?) {
        if let client = client() { commitComposition(client) }
        engine.setEnglishMode(!engine.isEnglishMode)
    }

    @objc private func aiOff(_ sender: Any?) { AI.setMode(.off) }
    @objc private func aiSaver(_ sender: Any?) { AI.setMode(.saver) }
    @objc private func aiStandard(_ sender: Any?) { AI.setMode(.standard) }
    @objc private func aiQuality(_ sender: Any?) { AI.setMode(.quality) }
    @objc private func toggleAutoPause(_ sender: Any?) { AI.autoPause.toggle() }
    @objc private func downloadLargeModel(_ sender: Any?) { LargeModel.download() }
    @objc private func cancelLargeModel(_ sender: Any?) { LargeModel.cancel() }
    @objc private func removeLargeModel(_ sender: Any?) { LargeModel.remove() }

    @objc private func toggleRequireTones(_ sender: Any?) { Shared.requireTones.toggle() }
    @objc private func toggleShowEmoji(_ sender: Any?) { Shared.showEmoji.toggle() }

    @objc private func editPhrases(_ sender: Any?) { PhraseEditor.open() }

    @objc private func clearLearned(_ sender: Any?) {
        Shared.classifier.learned.clear()
        Shared.classifier.history.clear()
    }
}
