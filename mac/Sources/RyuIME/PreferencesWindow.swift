import AppKit
import RyuInput
import RyuKit
import SwiftUI
import UniformTypeIdentifiers

/// 環境設定: one window in the input method's own process, opened from the
/// input menu. Settings go to `UserDefaults` (see `Preferences`), registered
/// words to `Engine.userDictionary`.
final class PreferencesWindow: NSObject, NSWindowDelegate {
    static let shared = PreferencesWindow()

    enum Tab: Hashable { case general, dictionary, learning }

    private var window: NSWindow?
    private let state = PreferencesState()

    /// `register`: open the dictionary with a new word holding this text.
    func show(_ tab: Tab, register: String? = nil) {
        state.tab = tab
        state.dictionary.reload()
        if let register { state.dictionary.newWord(surface: register) }
        let window = self.window ?? makeWindow()
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 460),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Ryu 環境設定"
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: PreferencesView(state: state))
        window.setContentSize(NSSize(width: 680, height: 460))
        window.center()
        window.delegate = self
        return window
    }

    /// The updater does not restart the process while this is open.
    var isVisible: Bool { window?.isVisible ?? false }

    func windowWillClose(_ notification: Notification) {
        Engine.shared.saveUserDictionaryNow()
    }
}

final class PreferencesState: ObservableObject {
    @Published var tab = PreferencesWindow.Tab.general
    let dictionary = DictionaryModel()
}

// MARK: views

struct PreferencesView: View {
    @ObservedObject var state: PreferencesState

    var body: some View {
        TabView(selection: $state.tab) {
            GeneralView()
                .tabItem { Label("一般", systemImage: "gearshape") }
                .tag(PreferencesWindow.Tab.general)
            DictionaryView(model: state.dictionary)
                .tabItem { Label("ユーザー辞書", systemImage: "character.book.closed") }
                .tag(PreferencesWindow.Tab.dictionary)
            LearningView()
                .tabItem { Label("学習", systemImage: "brain") }
                .tag(PreferencesWindow.Tab.learning)
        }
        .padding()
        .frame(minWidth: 600, minHeight: 400)
    }
}

struct GeneralView: View {
    @AppStorage(Preferences.punctuationKey) private var punctuation = SymbolStyle.Punctuation.japanese
    @AppStorage(Preferences.marksKey) private var marks = SymbolStyle.Width.full
    @AppStorage(Preferences.liveKey) private var live = true
    @AppStorage(Preferences.suggestKey) private var suggest = true
    @AppStorage(Preferences.commandsKey) private var commands = true
    @AppStorage(Preferences.prefixesKey) private var prefixes = Preferences.defaultPrefixes
    @AppStorage(Preferences.autoUpdateKey) private var autoUpdate = true
    @ObservedObject private var update = Updater.shared.status

    private static let example = "ko-hi-,ocha.nani!?"

    var body: some View {
        Form {
            Section("句読点・記号") {
                Picker("句読点", selection: $punctuation) {
                    ForEach(SymbolStyle.Punctuation.allCases, id: \.self) { style in
                        Text(Self.label(style)).tag(style)
                    }
                }
                Picker("！と？", selection: $marks) {
                    Text("！？（全角）").tag(SymbolStyle.Width.full)
                    Text("!?（半角）").tag(SymbolStyle.Width.half)
                }
                LabeledContent("例") {
                    Text("\(Self.example) → \(preview)").font(.body.monospaced()).textSelection(.enabled)
                }
            }
            Section("変換") {
                Toggle("ライブ変換", isOn: $live)
                Toggle("入力中も候補を表示", isOn: $suggest).disabled(!live)
            }
            Section {
                Toggle("AI ツールのコマンドを英数のまま入力（/ @ ! ?）", isOn: $commands)
            } footer: {
                Text("行頭や空白の後の /plan・@ファイル、行頭の !コマンド・? を変換せずにアプリへ渡します。文中の / は「・」のままです。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                TextField("前置きキー（Ctrl+）", text: $prefixes, prompt: Text(Preferences.defaultPrefixes))
                    .font(.body.monospaced())
            } footer: {
                Text("ここに並べた Ctrl のキー（空白で区切る）をアプリに渡した後、次の1キーを変換せずにアプリへ渡します。tmux の Ctrl+B → c、Emacs の C-x b など。Esc で取り消します。m を入れると、Ctrl+M は入力中も Enter ではなく前置きキーになります。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("自動でアップデート", isOn: $autoUpdate)
                LabeledContent("この版") { Text(verbatim: Updater.shared.current?.description ?? "不明") }
                HStack {
                    Button("今すぐ確認") { Updater.shared.checkNow() }.disabled(update.checking)
                    if update.checking {
                        ProgressView().controlSize(.small)
                    } else if let message = update.message {
                        Text(message).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
            } header: {
                Text("アップデート")
            } footer: {
                Text("GitHub の新しいリリースを数時間おきに確かめ、署名が合えば入れ替えます。切り替わるのは、しばらく入力していない時です。学習とユーザー辞書はそのまま残ります。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var preview: String {
        var buffer = RomajiBuffer(style: SymbolStyle(punctuation: punctuation, marks: marks))
        buffer.type(Self.example)
        buffer.flush()
        return buffer.kana
    }

    static func label(_ style: SymbolStyle.Punctuation) -> String {
        let marks = style.marks
        return style == .half ? "\(marks.comma) \(marks.period)（半角）" : marks.comma + marks.period
    }
}

struct LearningView: View {
    @AppStorage(Preferences.learningKey) private var learning = true
    @AppStorage(Preferences.contributeKey) private var contribute = false
    @State private var confirmingReset = false
    @State private var resetDone = false

    var body: some View {
        Form {
            Section {
                Toggle("学習する", isOn: $learning)
                Text("ライブ変換で出た1位をやめて別の候補を選んだ時だけ、その選び方を覚えます。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section {
                Toggle("学習データの提供に協力する", isOn: $contribute)
                Text("今は同意を記録するだけで、何も送りません。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section {
                HStack {
                    Button("学習をリセット…") { confirmingReset = true }
                    if resetDone { Text("リセットしました").foregroundStyle(.secondary) }
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("学習した内容をすべて消しますか？", isPresented: $confirmingReset) {
            Button("リセット", role: .destructive) {
                Engine.shared.resetLearning()
                resetDone = true
            }
        } message: {
            Text("ユーザー辞書は消えません。")
        }
    }
}

// MARK: user dictionary

/// The list is shown read-only; a word is edited in the form above it.
/// (Text fields inside the table's rows are recycled as rows move, so typing
/// there could land in the row next to the one being edited.)
final class DictionaryModel: ObservableObject {
    struct Row: Identifiable, Hashable {
        let id = UUID()
        var word: UserWord
    }

    @Published var rows: [Row] = []
    /// Choosing one row loads it into the form; anything else empties the form.
    @Published var selection = Set<Row.ID>() {
        didSet { if selection != oldValue { selectionChanged() } }
    }
    @Published var search = ""
    @Published var message: String?
    /// The form: a new word, or the row `editing` points to.
    @Published var draft = DictionaryModel.empty
    @Published private(set) var editing: Row.ID?

    static let empty = UserWord(reading: "", surface: "")

    var visible: [Row] {
        let query = search.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return rows }
        return rows.filter {
            $0.word.reading.localizedCaseInsensitiveContains(query) || $0.word.surface.localizedCaseInsensitiveContains(query)
                || $0.word.comment.localizedCaseInsensitiveContains(query)
        }
    }

    var words: [UserWord] { rows.map(\.word) }

    /// The form as it would be saved: reading normalized, surface trimmed.
    var normalizedDraft: UserWord {
        var word = draft
        word.reading = Preferences.reading(word.reading)
        word.surface = word.surface.trimmingCharacters(in: .whitespaces)
        word.comment = word.comment.trimmingCharacters(in: .whitespaces)
        return word
    }

    var canSave: Bool {
        let word = normalizedDraft
        return !word.reading.isEmpty && !word.surface.isEmpty
    }

    func reload() {
        let saved = Engine.shared.userDictionary.words
        if saved != words {
            rows = saved.map { Row(word: $0) }
            selection = []
        }
        if !Engine.shared.userDictionaryWritable {
            message = "辞書ファイルを読めなかったので、変更はファイルに保存しません。"
        }
    }

    private func save() {
        Engine.shared.updateUserDictionary(words)
    }

    private func selectionChanged() {
        if selection.count == 1, let id = selection.first, let row = rows.first(where: { $0.id == id }) {
            editing = id
            draft = row.word
        } else if editing != nil {
            editing = nil
            draft = Self.empty
        }
    }

    /// An empty form for a new word. A kana `surface` also fills the reading.
    func newWord(surface: String = "") {
        selection = []
        editing = nil
        let kana = !surface.isEmpty && surface.allSatisfy { ("ぁ"..."ゖ").contains($0) || ("ァ"..."ヺ").contains($0) || $0 == "ー" }
        draft = UserWord(reading: kana ? Preferences.reading(surface) : "", surface: surface)
    }

    /// Save the form: change the row being edited, or add a new word at the top.
    /// Returns whether it was saved.
    @discardableResult
    func saveDraft() -> Bool {
        let word = normalizedDraft
        guard !word.reading.isEmpty, !word.surface.isEmpty else {
            message = "読みと単語を入れてください。"
            return false
        }
        if word.reading.contains(where: { $0.isASCII && $0.isLetter }) {
            message = "読みをかなにできませんでした（\(word.reading)）。"
            return false
        }
        if rows.contains(where: { $0.id != editing && $0.word.sameWord(word) }) {
            message = "「\(word.surface)」（\(word.reading)）は登録済みです。"
            return false
        }
        if let editing, let index = rows.firstIndex(where: { $0.id == editing }) {
            rows[index].word = word
            draft = word
            message = "「\(word.surface)」を更新しました。"
        } else {
            rows.insert(Row(word: word), at: 0)
            draft = Self.empty
            message = "「\(word.surface)」（\(word.reading)）を登録しました。"
        }
        save()
        return true
    }

    func deleteSelection() {
        guard !selection.isEmpty else { return }
        let count = selection.count
        rows.removeAll { selection.contains($0.id) }
        selection = []
        save()
        message = "\(count) 語を削除しました。"
    }

    func importFile(_ url: URL) {
        guard let data = try? Data(contentsOf: url), let text = UserDictionaryFormat.decode(data) else {
            message = "\(url.lastPathComponent) を読めませんでした（UTF-8 か UTF-16 のテキストを選んでください）。"
            return
        }
        let parsed = UserDictionaryFormat.parse(text)
        var added = 0, duplicates = 0
        for var word in parsed.words {
            word.reading = Preferences.reading(word.reading)
            if rows.contains(where: { $0.word.sameWord(word) }) { duplicates += 1; continue }
            rows.append(Row(word: word))
            added += 1
        }
        save()
        var parts = ["\(added) 件を追加しました。"]
        if duplicates > 0 { parts.append("\(duplicates) 件は登録済みなので飛ばしました。") }
        if !parsed.skipped.isEmpty {
            let lines = parsed.skipped.prefix(10).map(String.init).joined(separator: ", ")
            parts.append("\(parsed.skipped.count) 行は品詞に対応していないか、読み・単語が無いので飛ばしました（\(lines)\(parsed.skipped.count > 10 ? " …" : "") 行目）。")
        }
        message = parts.joined(separator: " ")
    }

    func exportFile(_ url: URL) {
        do {
            try Data(UserDictionaryFormat.format(words).utf8).write(to: url, options: .atomic)
            message = "\(words.count) 件を書き出しました。"
        } catch {
            message = "書き出せませんでした（\(error.localizedDescription)）。"
        }
    }
}

struct DictionaryView: View {
    @ObservedObject var model: DictionaryModel
    @FocusState private var focus: Field?

    enum Field: Hashable { case reading, surface, comment }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            form
            Divider()
            HStack {
                TextField("検索", text: $model.search).textFieldStyle(.roundedBorder).frame(maxWidth: 220)
                Spacer()
                Button("インポート…", action: importFile)
                Button("エクスポート…", action: exportFile)
            }
            Table(model.visible, selection: $model.selection) {
                TableColumn("読み") { Text($0.word.reading) }
                TableColumn("単語") { Text($0.word.surface) }
                TableColumn("品詞") { Text($0.word.pos.rawValue) }.width(min: 70, ideal: 90)
                TableColumn("コメント") { Text($0.word.comment).foregroundStyle(.secondary) }
            }
            .onDeleteCommand(perform: model.deleteSelection)
            HStack {
                Button(action: model.deleteSelection) { Label("削除", systemImage: "minus") }
                    .disabled(model.selection.isEmpty)
                Text("\(model.rows.count) 語").foregroundStyle(.secondary)
                Spacer()
            }
            if let message = model.message {
                Text(message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onReceive(model.$editing) { _ in
            // A new word (or a word just chosen) starts at the reading.
            if model.draft.reading.isEmpty { focus = .reading }
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 6) {
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                GridRow {
                    Text("読み")
                    TextField("よみ（ローマ字でも可）", text: $model.draft.reading)
                        .focused($focus, equals: .reading)
                        .onSubmit { focus = .surface }
                    Text("単語")
                    TextField("単語", text: $model.draft.surface)
                        .focused($focus, equals: .surface)
                        .onSubmit(save)
                }
                GridRow {
                    Text("品詞")
                    Picker("", selection: $model.draft.pos) {
                        ForEach(UserPOS.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .labelsHidden()
                    Text("コメント")
                    TextField("", text: $model.draft.comment)
                        .focused($focus, equals: .comment)
                        .onSubmit(save)
                }
            }
            HStack {
                if model.editing == nil {
                    Button("登録", action: save).keyboardShortcut(.defaultAction).disabled(!model.canSave)
                } else {
                    Button("更新", action: save).keyboardShortcut(.defaultAction).disabled(!model.canSave)
                    Button("新しい単語") { model.newWord(); focus = .reading }
                }
                if !model.draft.reading.isEmpty, model.normalizedDraft.reading != model.draft.reading {
                    Text("読み：\(model.normalizedDraft.reading)").foregroundStyle(.secondary)
                }
                Spacer()
            }
            Text("読みを全部打つと、登録した単語が1位になります。文の中では、辞書の同じ読みの語より少し優先します。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func save() {
        let adding = model.editing == nil
        if model.saveDraft(), adding { focus = .reading }
    }

    private func importFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText, .tabSeparatedText, .text]
        panel.allowsMultipleSelection = false
        panel.message = "Google 日本語入力・Mozc・MS-IME の書き出したテキスト（読み・単語・品詞・コメントのタブ区切り）"
        if panel.runModal() == .OK, let url = panel.url { model.importFile(url) }
    }

    private func exportFile() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "ryu-user-dictionary.txt"
        panel.allowedContentTypes = [.plainText]
        if panel.runModal() == .OK, let url = panel.url { model.exportFile(url) }
    }
}
