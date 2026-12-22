import AppKit
import CryptoKit
import Observation

/// 変更ハイライトの比較の基準
enum BaselineSource: Hashable {
    /// 開いた時点、または最後に「確認済み」にした時点（タブを開いたまま終了したら、次回も続きから）
    case reviewed
    /// git の最後のコミット（HEAD）
    case gitHead
}

enum ViewMode: String, CaseIterable {
    case preview, editor

    var title: String { self == .preview ? "プレビュー" : "エディタ" }
}

/// 1つの文書（＝1ウィンドウ）の状態。
@Observable
@MainActor
final class DocumentModel {
    let url: URL
    /// 表示中の内容（エディタで編集すると未保存の内容になる）
    private(set) var text = ""
    /// 本文から作った HTML・見出し・文字数。大きな文書では作るのに時間がかかるので、メインスレッドの外で作る（`refreshDerived`）。
    private(set) var rendered = RenderedMarkdown()
    /// 開いてから一度でも描画を作り終えた（それまではプレビューに何も渡さない）
    private(set) var hasRendered = false
    /// 開けなかった理由（「読み込めませんでした」の説明として出す）
    private(set) var loadError: String?
    /// 外部更新を読み込み直せなかった理由（バナーに出す。表示は最後に読んだ内容のまま）
    private(set) var reloadError: String?
    private(set) var mode = ViewMode.preview
    /// 未保存の編集がある
    private(set) var isDirty = false
    /// 未保存の編集中に外部で更新されたディスクの内容。ユーザーが「再読み込み」か「上書き保存」を選ぶまで保留する。
    private(set) var pendingDiskText: String?
    var selectionCount = 0
    /// ファイルの最終更新日時（開いた時・外部更新・自分の保存で読み直す）。ステータスバーに出す。
    private(set) var modifiedAt: Date?
    /// 開いてから（「確認済み」にしてから）外部で更新された回数
    private(set) var externalUpdateCount = 0
    /// 左の見出し一覧（TOC）を表示しているか
    var sidebarVisible = true
    /// 画面上部に見えている位置が属する見出しの行（見出し一覧の選択をスクロールに追従させる）
    private(set) var activeHeadingLine: Int?

    // 検索（Cmd+F）
    private(set) var isSearching = false
    var searchQuery = "" {
        didSet {
            if searchQuery != oldValue {
                replacedCount = nil
                scheduleSearch()
            }
        }
    }
    private(set) var searchResultCount = 0
    /// 置換の欄を出しているか（エディタの時だけ使える）
    private(set) var isReplacing = false
    var replacement = ""
    /// 「すべて置換」で置き換えた件数。検索語を変えるまで件数の代わりに出す。
    private(set) var replacedCount: Int?
    private(set) var searchCurrentIndex = 0
    /// 検索欄にフォーカスを移す合図（値が変わるたびに移す）
    private(set) var searchFocusRequest = 0
    @ObservationIgnored private var searchRanges: [NSRange] = []
    @ObservationIgnored private var searchIndex: NormalizedText?
    @ObservationIgnored private var searchTask: Task<Void, Never>?

    /// 確認済み（ベースライン）以降の変更。外部更新が続いても累積するので消えない。
    private(set) var changes = LineChanges()
    /// 直近の外部更新 1 回分の変更。
    private(set) var latestChanges = LineChanges()
    /// サイドバーの「変更」欄（変更のかたまりを文書順に）。変更が変わった時だけ作り直す（スクロールのたびに作らない）。
    private(set) var changeItems: [ChangeItem] = []
    /// 付箋（行順）
    private(set) var bookmarks: [Bookmark] = []
    /// 付箋の行番号が指している内容。本文が変わったら、ここからの差分で付箋を追従させる。
    @ObservationIgnored private var bookmarkText = ""
    @ObservationIgnored private let bookmarkStore: BookmarkStore

    /// 最後にディスクから読んだ／ディスクへ書いた内容
    @ObservationIgnored private var savedText = ""
    @ObservationIgnored private var format = FileFormat()
    private(set) var baselineSource = BaselineSource.reviewed
    /// 開いた時点か、最後に「確認済み」にした時点の内容。保存済みの写し（`BaselineStore`）があれば、その内容。
    @ObservationIgnored private var reviewedBaseline = ""
    /// 保存済みの基準を読んでいる途中（読み終わってから最初の描画を作る）
    @ObservationIgnored private var baselineLoadTask: Task<Void, Never>?
    /// git HEAD 時点の内容
    @ObservationIgnored private var gitBaseline: String?
    @ObservationIgnored private var watcher: FileWatcher?
    @ObservationIgnored private var retriedEmptyRead = false
    @ObservationIgnored private var renderTask: Task<Void, Never>?
    /// `rendered` を作った本文（今の本文と違えば、作り直しを待っている）
    @ObservationIgnored private var renderedText: String?
    /// まだ反映していない外部更新の前の内容（「最新の更新」の差分の元）。作り直しが取り消されても引き継ぐ。
    @ObservationIgnored private var pendingLatestFrom: String?
    /// 描画ができてから移動する見出し（ほかの文書のリンクで開いた直後）
    @ObservationIgnored private var pendingFragment: String?
    @ObservationIgnored private var saveScrollTask: Task<Void, Never>?
    /// エディタで編集が始まった（IME の変換中を含む）。この間の外部更新は未保存の編集と同じく保留する。
    @ObservationIgnored private var isEditing = false
    /// 外部更新の後、最初の ⌘J は最新の変更の先頭へ飛ぶ。
    @ObservationIgnored private var jumpToLatestFirst = false
    /// 直前に ⌘J／⇧⌘J で移動した変更箇所と、移動した直後の表示位置。表示位置がそのままなら続けて押されたとみなし、
    /// その先（手前）から探す。行番号で比べると、空行（削除の位置など）へ移動したときに画面上部の要素が別の行になり、
    /// 同じ所へ移動し続けてしまうため。
    @ObservationIgnored private var lastJump: (line: Int, position: ScrollPosition?)?
    /// 戻る（⌘[）・進む（⌘]）の履歴。見出し一覧・⌘J・付箋・文書内リンク・ルーラーで移動する前の位置を積む。
    @ObservationIgnored private var backStack: [ScrollPosition] = []
    @ObservationIgnored private var forwardStack: [ScrollPosition] = []
    /// トラックパッドの2本指のスワイプで戻る／進む途中の印（端から出てくる矢印）
    private(set) var swipeIndicator: SwipeIndicator?
    @ObservationIgnored private var swipe: SwipeState?
    /// スワイプした後の慣性のスクロールを本文に渡さない
    @ObservationIgnored private var swallowsMomentum = false

    /// 画面上部に見えている位置（表示中のビューから通知される）。モード切り替えと再開時の基準。
    @ObservationIgnored private(set) var scrollPosition: ScrollPosition
    /// ウィンドウの取り消しの履歴（エディタの NSTextView と共通）
    @ObservationIgnored weak var undoManager: UndoManager?
    @ObservationIgnored weak var preview: PreviewView.Coordinator?
    @ObservationIgnored weak var editor: EditorView.Coordinator?
    @ObservationIgnored var onDirtyChange: ((Bool) -> Void)?
    /// 外部でファイルの内容が変わった（保留した場合も含む）。見ていないタブに印を付けるため。
    @ObservationIgnored var onExternalUpdate: (() -> Void)?
    /// 操作できなかったことを知らせる（題と説明）。テストはダイアログを出さずに受け取る。
    @ObservationIgnored var showNotice: @MainActor (String, String) -> Void = DocumentModel.runAlert
    /// メモのある付箋を外してよいか確かめる（消えるメモの件数）。テストはダイアログを出さずに答える。
    @ObservationIgnored var confirmRemovingMemos: @MainActor (Int) -> Bool = DocumentModel.runMemoAlert

    init(url: URL, bookmarkStore: BookmarkStore = BookmarkStore()) {
        self.url = url
        self.bookmarkStore = bookmarkStore
        scrollPosition = ScrollMemory.load(for: url) ?? ScrollPosition()
    }

    var statusText: String {
        let total = "全 \(rendered.charCount.formatted())文字"
        return selectionCount > 0 ? "選択 \(selectionCount.formatted())文字 / \(total)" : total
    }

    var changeCount: Int { changes.jumpLines.count }

    /// プレビューとエディタに渡す印（変更ハイライトと付箋）
    var marks: PreviewMarks {
        PreviewMarks(changes: changes, latest: latestChanges, bookmarks: bookmarks.map(\.line))
    }

    /// 比較の基準（S0）
    private var baseline: String {
        baselineSource == .gitHead ? gitBaseline ?? reviewedBaseline : reviewedBaseline
    }

    func load() {
        do {
            (text, format) = try Self.readText(at: url)
            savedText = text
            reviewedBaseline = text
            loadReviewedBaseline()
            loadError = nil
            refreshModifiedAt()
            let stored = bookmarkStore.load(for: url)
            bookmarks = Bookmarks.relocate(stored, in: text)
            bookmarkText = text
            if bookmarks != stored { bookmarkStore.save(bookmarks, for: url) }
            watcher = FileWatcher(url: url) { [weak self] in self?.reloadFromDisk() }
            // 前回 git HEAD と比較していたなら引き継ぐ（git 管理外なら黙って通常の基準のまま）
            if AppSettings.shared.compareWithGitHead {
                Task { await loadGitBaseline(showErrors: false) }
            }
        } catch {
            loadError = error.localizedDescription
        }
    }

    func close() {
        watcher?.stop()
        watcher = nil
        renderTask?.cancel()
        baselineLoadTask?.cancel()
        saveScrollTask?.cancel()
        ScrollMemory.save(scrollPosition, for: url)
    }

    /// 保存済みの基準があれば使い（閉じている間の書き換えも未確認の変更になる）、無ければ開いた時点の内容を保存する。
    /// 最初の描画はこの後に作る（印の無い本文を一瞬見せないように）。
    private func loadReviewedBaseline() {
        let path = url.path
        baselineLoadTask = Task { [weak self] in
            let stored = await BaselineStore.shared.load(for: path)
            guard let self else { return }
            // 読んでいる間に「確認済み」にしていたら、そちらを優先する
            if !Task.isCancelled {
                if let stored {
                    self.reviewedBaseline = stored
                } else {
                    BaselineStore.shared.save(self.reviewedBaseline, for: path)
                }
            }
            self.baselineLoadTask = nil
            self.refreshDerived()
        }
    }

    // MARK: 外部更新

    /// ディスクを読み直して反映する（監視の知らせで呼ぶ）。
    func reloadFromDisk() {
        let newText: String, newFormat: FileFormat
        do {
            (newText, newFormat) = try Self.readText(at: url)
        } catch CocoaError.fileReadNoSuchFile {
            reloadError = "ファイルが見つかりません。移動または削除された可能性があります（元の場所に戻れば自動で再読み込みします）。"
            return
        } catch {
            reloadError = "更新されたファイルを読み込めません：\(error.localizedDescription)表示は最後に読み込んだ内容のままです。"
            return
        }
        reloadError = nil
        // truncate → write の途中を読んだ可能性があるので、空なら一度だけ読み直す。
        if newText.isEmpty && !savedText.isEmpty && !retriedEmptyRead {
            retriedEmptyRead = true
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(300))
                self?.reloadFromDisk()
            }
            return
        }
        retriedEmptyRead = false
        // 自分の保存（内容が同じ）ならここで止まる
        guard newText != savedText else {
            adoptFormat(newFormat)
            pendingDiskText = nil
            return
        }
        format = newFormat
        if isDirty || isEditing {
            // もうバナーを出している内容なら、回数を数え直さない（保存を断るたびに読み直すため）
            guard newText != pendingDiskText else { return }
            pendingDiskText = newText
        } else {
            applyExternal(newText)
        }
        externalUpdateCount += 1
        refreshModifiedAt()
        onExternalUpdate?()
    }

    private func refreshModifiedAt() {
        modifiedAt = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private func applyExternal(_ newText: String) {
        // 外から書き換わったら、取り消しの履歴は使えない（エディタも同じく消す）
        undoManager?.removeAllActions()
        let previous = text
        savedText = newText
        text = newText
        pendingDiskText = nil
        lastJump = nil
        refreshDerived(latestFrom: pendingLatestFrom ?? previous)
        updateDirty()
        if isSearching { scheduleSearch(delay: 300) }
        // AI が書き換えと同時にコミットしていることもあるので、HEAD も読み直す
        if baselineSource == .gitHead {
            Task { await loadGitBaseline(showErrors: false) }
        }
    }

    // MARK: 比較の基準

    func setBaselineSource(_ source: BaselineSource) {
        switch source {
        case .reviewed:
            baselineSource = .reviewed
            AppSettings.shared.compareWithGitHead = false
            recomputeChanges()
        case .gitHead:
            Task { await loadGitBaseline(showErrors: true) }
        }
    }

    func toggleGitBaseline() {
        setBaselineSource(baselineSource == .gitHead ? .reviewed : .gitHead)
    }

    private func loadGitBaseline(showErrors: Bool) async {
        do {
            let (head, _) = try TextFile.decode(try await Git.headVersion(of: url))
            gitBaseline = head
            baselineSource = .gitHead
            AppSettings.shared.compareWithGitHead = true
            recomputeChanges()
        } catch {
            guard showErrors else { return }
            let alert = NSAlert()
            alert.messageText = "git HEAD と比較できません"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    private func recomputeChanges() {
        lastJump = nil
        refreshDerived()
    }

    /// バナーの「再読み込み」：編集を破棄してディスクの内容にする。
    func discardEditsAndReload() {
        guard let disk = pendingDiskText else { return }
        applyExternal(disk)
    }

    // MARK: 編集・保存

    func editorWillChange() {
        isEditing = true
    }

    /// エディタからの変更通知（IME の変換中は呼ばれない）。
    func editorTextDidChange(_ newText: String) {
        isEditing = false
        guard newText != text else { return }
        text = newText
        clearLatestChanges()
        updateDirty()
        // 文字数・プレビュー・差分の再計算は打鍵ごとではなく、少し落ち着いてから
        refreshDerived(after: .milliseconds(300))
        if isSearching { scheduleSearch(delay: 300) }
    }

    // MARK: 印刷・PDF

    /// ⌘P：プレビューを印刷する（エディタ表示中でも、描画した本文を印刷する）。
    func printDocument() {
        preview?.printDocument(toPDF: nil)
    }

    /// 「PDF として書き出す…」：保存先を選んで、印刷と同じページ割りの PDF にする。
    func exportPDF() {
        guard let window = preview?.webView.window else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.directoryURL = url.deletingLastPathComponent()
        panel.nameFieldStringValue = url.deletingPathExtension().lastPathComponent + ".pdf"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let destination = panel.url else { return }
            self?.preview?.printDocument(toPDF: destination)
        }
    }

    /// プレビューのチェックボックスのクリック。未保存の編集が無ければすぐ保存する（AI の TODO に印を付ける用途）。
    func toggleTask(line: Int) {
        // 古い描画の行番号は、今の本文では別の項目を指すことがある
        guard marksAreCurrent else {
            NSSound.beep()
            return
        }
        guard let newText = MarkdownFormatter.toggleTask(in: text, line: line) else { return }
        replaceText(with: newText, action: "チェックボックスの切り替え")
    }

    private var hasNoUnsavedEdits: Bool { !isDirty && !isEditing && pendingDiskText == nil }

    /// 文書側で行う書き換え（チェックボックス・変更を戻す）。未保存の編集が無ければすぐ保存し、あれば本文だけ書き換えて
    /// 未保存のままにする（ほかの編集を勝手に保存しない）。⌘Z で戻せる（取り消し・やり直しも同じ書き換えで、同じく未保存の
    /// 編集が無ければすぐ保存する）。expected は取り消し・やり直しの時に、その書き換えの直後の内容。違えば
    /// （外部更新などで変わった）何もしない。
    private func replaceText(with newText: String, action: String, expected: String? = nil) {
        guard expected == nil || expected == text else {
            NSSound.beep()
            return
        }
        let oldText = text
        let wasClean = hasNoUnsavedEdits
        // すぐ保存する時は、本文を変える前にディスクを確かめる（AI が書いた直後は監視の知らせがまだ届いていない。
        // 変えてから断ると、古い内容への操作が未保存の編集として残る）
        if wasClean {
            let disk = checkDisk()
            guard disk == .unchanged else {
                refuseStaleChange(disk)
                return
            }
        }
        // エディタがあれば本文の編集として映す（外部更新と違って、エディタの取り消しの履歴を消さない）
        if editor?.applyWithoutUndo(from: text, to: newText) != true {
            text = newText
        }
        undoManager?.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { model.replaceText(with: oldText, action: action, expected: newText) }
        }
        undoManager?.setActionName(action)
        clearLatestChanges()
        refreshDerived()
        updateDirty()
        if wasClean && isDirty { write() }
        if isSearching { scheduleSearch(delay: 300) }
    }

    /// 書き換えを断って読み直す。取り消し・やり直しの最中に呼ばれることがあり、読み直すと取り消しの履歴を消すので、
    /// 一拍おいてから行う。
    private func refuseStaleChange(_ disk: DiskState) {
        NSSound.beep()
        Task {
            reloadFromDisk()
            // 無い・読めない時は、読み直した時のバナーで知らせる
            guard disk == .changed else { return }
            showNotice("ファイルを書き換えませんでした", "ファイルがたった今、外部で更新されました。新しい内容を確かめてから、もう一度操作してください。")
        }
    }

    /// Cmd+S。元の文字コード・改行コード・BOM のまま、アトミックに書き込む。
    /// ディスクが最後に読み書きした内容と違えば書かずに読み直す（未保存の編集があるのでバナーになる）。
    /// ファイルが無ければ作り直す。overwrite はバナーの「上書き保存」で、確かめずに書く。
    func save(overwrite: Bool = false) {
        guard isDirty || pendingDiskText != nil else { return }
        if !overwrite {
            let disk = checkDisk()
            guard disk == .unchanged || disk == .missing else {
                NSSound.beep()
                reloadFromDisk()
                return
            }
        }
        write()
    }

    private enum DiskState {
        /// 本文は最後に読み書きした内容のまま
        case unchanged
        case changed, missing
        /// 大きすぎる・文字コードを判別できないなど（中身が分からないので、書かない）
        case unreadable
    }

    /// 書き込む直前の確かめ。改行コードや BOM だけが変わっていれば、覚え直してそのまま書けるようにする。
    private func checkDisk() -> DiskState {
        do {
            let (diskText, diskFormat) = try Self.readText(at: url)
            guard diskText == savedText else { return .changed }
            adoptFormat(diskFormat)
            return .unchanged
        } catch CocoaError.fileReadNoSuchFile {
            return .missing
        } catch {
            return .unreadable
        }
    }

    /// 本文が同じで改行コードや BOM だけが変わることもあるので、覚え直す（次の保存で元に戻さないように）。
    /// ただし改行の無い内容からは改行コードが、英数字だけの内容からは文字コードが分からないので、前のままにする。
    private func adoptFormat(_ diskFormat: FileFormat) {
        var adopted = diskFormat
        if !savedText.utf8.contains(10) { adopted.lineEnding = format.lineEnding }
        // BOM があれば UTF-8 と分かる
        if !adopted.hasBOM && savedText.utf8.allSatisfy({ $0 < 0x80 }) { adopted.encoding = format.encoding }
        format = adopted
    }

    private func write() {
        do {
            try format.encode(text).write(to: url, options: .atomic)
            savedText = text
            pendingDiskText = nil
            reloadError = nil
            updateDirty()
            refreshModifiedAt()
        } catch {
            showNotice("保存できませんでした", error.localizedDescription)
        }
    }

    private static func runAlert(title: String, text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.runModal()
    }

    private func updateDirty() {
        let dirty = text != savedText
        guard dirty != isDirty else { return }
        isDirty = dirty
        onDirtyChange?(dirty)
    }

    /// 書式メニュー・ツールバー・ショートカットから。エディタ表示中だけ使える。
    func applyFormat(_ format: MarkdownFormat) {
        guard mode == .editor, let editor else {
            NSSound.beep()
            return
        }
        editor.apply(format)
    }

    // MARK: 表示モード

    func toggleMode() {
        setMode(mode == .preview ? .editor : .preview)
    }

    func setMode(_ newMode: ViewMode) {
        guard newMode != mode else { return }
        if mode == .editor, let position = editor?.topPosition() {
            scrollPosition = position
        }
        mode = newMode
        selectionCount = 0
        if newMode == .preview {
            // エディタの編集を待たずに描き直す（描き終わるまでは前の描画のまま見せる）
            if renderedText != text { refreshDerived() }
            preview?.activate(at: scrollPosition)
        } else {
            editor?.activate(at: scrollPosition)
        }
        if isSearching { scheduleSearch(delay: 50) }
    }

    // MARK: 検索

    /// ⌘F は検索だけ、⌥⌘F は置換の欄も出す（プレビューで押したらエディタに切り替える。置換は元の文書に対して行うため）。
    func showSearch(replacing: Bool = false) {
        // エディタを初めて出す時はビューができるのを少し待ってから照合する
        let switching = replacing && mode != .editor
        if switching { setMode(.editor) }
        isReplacing = replacing
        isSearching = true
        searchFocusRequest += 1
        scheduleSearch(delay: switching ? 50 : 0)
    }

    func toggleReplace() {
        if isReplacing {
            isReplacing = false
        } else {
            showSearch(replacing: true)
        }
    }

    func hideSearch() {
        isSearching = false
        isReplacing = false
        replacedCount = nil
        searchTask?.cancel()
        searchRanges = []
        searchResultCount = 0
        preview?.clearSearch()
        editor?.showSearch([], current: -1)
    }

    /// Cmd+G / Shift+Cmd+G・検索欄で Return。
    func findNext(forward: Bool = true) {
        guard isSearching else {
            showSearch()
            return
        }
        guard !searchRanges.isEmpty else {
            NSSound.beep()
            return
        }
        let count = searchRanges.count
        searchCurrentIndex = (searchCurrentIndex + (forward ? 1 : -1) + count) % count
        switch mode {
        case .editor:
            editor?.showSearch(searchRanges, current: searchCurrentIndex)
        case .preview:
            let ranges = searchRanges, index = searchCurrentIndex
            Task { await preview?.highlightSearch(ranges, current: index) }
        }
    }

    /// 今の一致を置き換え、その後ろの一致を次の対象にする。
    func replaceCurrent() {
        guard mode == .editor, let editor, searchRanges.indices.contains(searchCurrentIndex) else {
            NSSound.beep()
            return
        }
        let edit = SearchReplace.replace(searchRanges[searchCurrentIndex], with: replacement)
        guard editor.apply(edit) else { return }
        replacedCount = nil
        searchAgain(from: NSMaxRange(edit.selection))
    }

    /// すべての一致を置き換える（⌘Z の1回で戻せる）。
    func replaceAll() {
        guard mode == .editor, let editor,
              let edit = SearchReplace.replaceAll(searchRanges, with: replacement, in: editor.currentText) else {
            NSSound.beep()
            return
        }
        let count = searchRanges.count
        guard editor.apply(edit) else { return }
        searchAgain(from: edit.selection.location)
        replacedCount = count
    }

    /// 置き換えた直後に照合し直す（編集で予約された遅い再検索は取り消し、対象を location 以降の最初の一致にする）。
    private func searchAgain(from location: Int) {
        guard let editor else { return }
        searchTask?.cancel()
        let text = editor.currentText, query = searchQuery
        // 照合し終わるまでは古い範囲で置き換えない
        searchRanges = []
        searchTask = Task { [weak self] in
            guard let self else { return }
            let ranges = await self.matches(of: query, in: text)
            guard !Task.isCancelled, query == self.searchQuery, editor.currentText == text else { return }
            self.searchRanges = ranges
            self.searchResultCount = ranges.count
            self.searchCurrentIndex = ranges.firstIndex { $0.location >= location } ?? 0
            editor.showSearch(ranges, current: self.searchCurrentIndex)
        }
    }

    private func scheduleSearch(delay milliseconds: Int = 120) {
        searchTask?.cancel()
        searchTask = Task { [weak self] in
            if milliseconds > 0 { try? await Task.sleep(for: .milliseconds(milliseconds)) }
            guard !Task.isCancelled else { return }
            await self?.performSearch()
        }
    }

    /// 表示中のビューの本文で照合し、ハイライトする。最初の一致は「画面に見えている位置以降」から選ぶ。
    private func performSearch() async {
        let query = searchQuery
        guard isSearching, !query.isEmpty else {
            searchRanges = []
            searchResultCount = 0
            searchCurrentIndex = 0
            preview?.clearSearch()
            editor?.showSearch([], current: -1)
            return
        }
        switch mode {
        case .editor:
            guard let editor else { return }
            let text = editor.currentText
            let ranges = await matches(of: query, in: text)
            guard !Task.isCancelled, query == searchQuery, mode == .editor, editor.currentText == text else { return }
            let visible = editor.firstVisibleCharacterIndex()
            searchRanges = ranges
            searchResultCount = ranges.count
            searchCurrentIndex = ranges.firstIndex { $0.location >= visible } ?? 0
            editor.showSearch(ranges, current: searchCurrentIndex)
        case .preview:
            guard let preview, let text = await preview.searchText(), query == searchQuery, mode == .preview else { return }
            let ranges = await matches(of: query, in: text)
            guard !Task.isCancelled, query == searchQuery, mode == .preview else { return }
            searchRanges = ranges
            searchResultCount = ranges.count
            searchCurrentIndex = max(0, await preview.highlightSearch(ranges, current: nil))
        }
    }

    /// 照合する。正規化は本文が変わったときだけやり直し（1MB で数百 ms かかる）、メインスレッドの外で行う。
    private func matches(of query: String, in text: String) async -> [NSRange] {
        if let index = searchIndex, index.source == text { return index.ranges(of: query) }
        let index = await Task.detached(priority: .userInitiated) { NormalizedText(text) }.value
        searchIndex = index
        return index.ranges(of: query)
    }

    // MARK: 変更箇所

    /// 確認済み：今の内容を新しいベースラインにする。
    /// git HEAD と比較していた場合も、今の内容を基準にする（＝通常の基準に戻る）。
    func markAsReviewed() {
        baselineLoadTask?.cancel()
        // 基準が変わらない時は、空の取り消し履歴を残さない
        if reviewedBaseline != text || baselineSource != .reviewed || !latestChanges.isEmpty {
            registerReviewUndo(action: "確認済みにする")
        }
        reviewedBaseline = text
        BaselineStore.shared.save(text, for: url.path)
        externalUpdateCount = 0
        baselineSource = .reviewed
        changes = LineChanges()
        latestChanges = LineChanges()
        pendingLatestFrom = nil
        changeItems = []
        jumpToLatestFirst = false
        // 作り直しの途中なら、新しい基準で作り直す（古い基準の差分を後から反映しない）
        if renderTask != nil { refreshDerived() }
        lastJump = nil
    }

    /// 「確認済み」で変わる状態。押し間違えると前の基準が写しごと無くなるので、⌘Z で戻せるように覚えておく。
    private struct ReviewState {
        let baseline: String
        let source: BaselineSource
        let updateCount: Int
        let latest: LineChanges
        let latestFrom: String?
        let jumpToLatestFirst: Bool
    }

    /// 今の状態に戻す取り消しを登録する。本文は変えないので、エディタの入力の取り消しの位置はずれない。
    /// 履歴は後ろから順に戻るので、戻す時の本文は押した時と同じ（外部更新が来たら履歴ごと消える）。
    private func registerReviewUndo(action: String) {
        let state = ReviewState(baseline: reviewedBaseline, source: baselineSource, updateCount: externalUpdateCount,
                                latest: latestChanges, latestFrom: pendingLatestFrom, jumpToLatestFirst: jumpToLatestFirst)
        undoManager?.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { model.restoreReview(state, action: action) }
        }
        undoManager?.setActionName(action)
    }

    private func restoreReview(_ state: ReviewState, action: String) {
        registerReviewUndo(action: action)  // やり直し
        reviewedBaseline = state.baseline
        BaselineStore.shared.save(state.baseline, for: url.path)
        baselineSource = state.source
        externalUpdateCount = state.updateCount
        latestChanges = state.latest
        pendingLatestFrom = state.latestFrom
        jumpToLatestFirst = state.jumpToLatestFirst
        recomputeChanges()
    }

    /// 見えている印が今の本文のものか（描き直しを待っている間の古い行番号で、別の項目やかたまりを操作しないように）。
    /// プレビューはさらに、画面が描き終えたかも確かめる（`PreviewView.Coordinator.isDrawn`）。
    var marksAreCurrent: Bool {
        renderedText == text && (editor?.currentText ?? text) == text
    }

    /// 1か所の変更を基準の内容に戻す（line は `LineHunk.line`）。⌘Z で取り消せる。
    func revertChange(line: Int) {
        guard marksAreCurrent else {
            NSSound.beep()
            return
        }
        let text = text, baseline = baseline
        Task { [weak self] in
            let reverted = await Task.detached(priority: .userInitiated) {
                LineDiff.reverting(hunkAt: line, from: baseline, to: text)
            }.value
            guard let self else { return }
            guard let reverted, self.text == text, self.baseline == baseline else {
                NSSound.beep()
                return
            }
            self.replaceText(with: reverted, action: "変更を戻す")
        }
    }

    /// 1か所の変更だけを確認済みにする：基準のそのかたまりを今の内容にする（line は `LineHunk.line`）。⌘Z で取り消せる。
    /// git HEAD と比較していた場合も、全体の「確認済み」と同じく通常の基準に移る（残りの差分は HEAD からのまま）。
    func acceptChange(line: Int) {
        guard marksAreCurrent else {
            NSSound.beep()
            return
        }
        let text = text, baseline = baseline
        Task { [weak self] in
            let accepted = await Task.detached(priority: .userInitiated) {
                LineDiff.accepting(hunkAt: line, from: baseline, to: text)
            }.value
            guard let self else { return }
            guard let accepted, self.text == text, self.baseline == baseline else {
                NSSound.beep()
                return
            }
            // 最後の1か所なら全体の「確認済み」と同じ（更新の回数も数え直す）
            guard accepted.baseline != text else {
                self.markAsReviewed()
                return
            }
            self.registerReviewUndo(action: "変更を確認済みにする")
            self.reviewedBaseline = accepted.baseline
            BaselineStore.shared.save(accepted.baseline, for: self.url.path)
            self.baselineSource = .reviewed
            self.latestChanges = self.latestChanges.excluding(accepted.lines)
            self.recomputeChanges()
        }
    }

    /// ⌘J：次の変更箇所へ。
    func jumpToNextChange() {
        jumpToChange(forward: true)
    }

    /// ⇧⌘J：前の変更箇所へ。
    func jumpToPreviousChange() {
        jumpToChange(forward: false)
    }

    /// 端まで行ったら反対の端へ回る。外部更新の後の最初の ⌘J だけは最新の変更の先頭へ飛ぶ（⇧⌘J は今の位置から手前へ）。
    private func jumpToChange(forward: Bool) {
        let target: Int?
        if forward, jumpToLatestFirst, let first = latestChanges.jumpLines.first {
            target = first
        } else if let last = lastJump, last.position == nil || last.position == scrollPosition || scrollPosition.contains(last.line) {
            // 移動してから表示位置が動いていない＝続けて押された。同じ要素内の変更で止まらないよう、移動先の先（手前）へ。
            target = forward ? changes.nextJumpLine(after: last.line, inclusive: false) : changes.previousJumpLine(before: last.line)
        } else {
            target = forward
                ? changes.nextJumpLine(after: scrollPosition.line, inclusive: true)
                : changes.previousJumpLine(before: scrollPosition.line)
        }
        guard let target else {
            NSSound.beep()
            return
        }
        jumpToLatestFirst = false
        recordJump()
        lastJump = (target, nil)  // 移動した直後の表示位置は、ビューからの通知で埋める
        switch mode {
        case .preview: preview?.jump(toLine: target)
        case .editor: editor?.jump(toLine: target)
        }
    }

    // MARK: 付箋

    /// lines のどれかに付箋があれば外し、無ければ先頭の行に付ける。
    /// プレビューでは1つの要素が複数行にまたがるので、要素の行をまとめて渡す。
    func toggleBookmark(lines: [Int]) {
        updateBookmarks()
        let targets = Set(lines)
        let existing = bookmarks.filter { targets.contains($0.line) }
        guard existing.isEmpty else {
            remove(existing)
            return
        }
        let textLines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard let line = lines.first, textLines.indices.contains(line - 1) else { return }
        bookmarks.append(Bookmark(line: line, snippet: Bookmarks.snippet(of: textLines[line - 1])))
        bookmarks.sort { $0.line < $1.line }
        bookmarkStore.save(bookmarks, for: url)
    }

    /// ⌘D：エディタではカーソルの行、プレビューでは画面上部に見えている要素。
    func toggleBookmarkAtCurrentPosition() {
        switch mode {
        case .editor:
            guard let line = editor?.cursorLine() else { return }
            toggleBookmark(lines: [line])
        case .preview:
            toggleBookmark(lines: Array(scrollPosition.line...max(scrollPosition.line, scrollPosition.endLine)))
        }
    }

    func removeBookmark(_ id: Bookmark.ID) {
        remove(bookmarks.filter { $0.id == id })
    }

    /// 付箋を外す。メモがあれば先に確かめる（⌘Z で戻す形にしないのは、外部更新のたびに取り消しの履歴が消えるため）。
    private func remove(_ targets: [Bookmark]) {
        let memoCount = targets.filter { $0.memo != nil }.count
        guard memoCount == 0 || confirmRemovingMemos(memoCount) else { return }
        // 確かめている間に外部更新で行が移ることがあるので、行番号ではなく目印で外す
        let ids = Set(targets.map(\.id))
        bookmarks.removeAll { ids.contains($0.id) }
        bookmarkStore.save(bookmarks, for: url)
    }

    private static func runMemoAlert(memoCount: Int) -> Bool {
        let alert = NSAlert()
        alert.messageText = "メモのある付箋を外しますか？"
        alert.informativeText = "付箋を外すと、書いたメモ（\(memoCount)件）も消えます。取り消せません。"
        let remove = alert.addButton(withTitle: "付箋を外す")
        remove.hasDestructiveAction = true
        remove.keyEquivalent = ""  // return の押し間違えで消さない
        alert.addButton(withTitle: "キャンセル").keyEquivalent = "\u{1b}"
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// 付箋のメモを書き換える（空なら消す）。入力のたびに呼び、入力欄がどう閉じても書いた分が残るようにする。
    func setMemo(_ memo: String, for id: Bookmark.ID) {
        updateBookmarks()
        guard let index = bookmarks.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = memo.trimmingCharacters(in: .whitespacesAndNewlines)
        let newMemo = trimmed.isEmpty ? nil : trimmed
        guard bookmarks[index].memo != newMemo else { return }
        bookmarks[index].memo = newMemo
        bookmarkStore.save(bookmarks, for: url)
    }

    var memoCount: Int { bookmarks.count { $0.memo != nil } }

    func removeAllBookmarks() {
        bookmarks = []
        bookmarkStore.save(bookmarks, for: url)
    }

    func goToBookmark(line: Int) {
        recordJump()
        switch mode {
        case .preview: preview?.jump(toLine: line)
        case .editor: editor?.jump(toLine: line)
        }
    }

    // MARK: 直し依頼と場所のコピー

    /// メモのある付箋をまとめた「直し依頼」。行番号と引用は、画面に出ている本文（未保存の編集を含む）のもの。
    func fixRequest() async -> String? {
        updateBookmarks()
        return Bookmarks.fixRequest(for: bookmarks, in: text, path: await projectPath())
    }

    func copyFixRequest() {
        Task {
            if let request = await fixRequest() { Self.copy(request) }
        }
    }

    func copyLocation(of id: Bookmark.ID) {
        updateBookmarks()
        guard let bookmark = bookmarks.first(where: { $0.id == id }) else { return }
        copyLocation(lines: bookmark.line...bookmark.line)
    }

    /// 「変更」欄の行。描き直しを待っている間は、一覧の行番号が古いので断る。
    func copyLocation(of item: ChangeItem) {
        guard marksAreCurrent else {
            NSSound.beep()
            return
        }
        copyLocation(lines: item.lines)
    }

    func copyLocation(lines: ClosedRange<Int>) {
        Task { Self.copy(Bookmarks.location(path: await projectPath(), lines: lines)) }
    }

    /// ディスクを見るので、メインスレッドの外で調べる。
    private func projectPath() async -> String {
        let url = url
        return await Task.detached(priority: .userInitiated) { ProjectRoot.path(of: url) }.value
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// 「最新の更新」は外部更新だけを指すので、自分の編集では消す。
    private func clearLatestChanges() {
        latestChanges = LineChanges()
        pendingLatestFrom = nil
    }

    // MARK: 本文から作るもの

    /// 本文から作るもの（描画・変更の差分・「変更」欄・付箋の追従）を作り直す。1MB の文書で数百 ms かかるので、
    /// メインスレッドの外で作り、できた時に本文が変わっていなければ反映する（変わっていれば次の作り直しに任せる）。
    /// latestFrom は外部更新の前の内容（「最新の更新」の差分を取る）。無ければ今の「最新の更新」をそのまま使う。
    private func refreshDerived(latestFrom previous: String? = nil, after delay: Duration? = nil) {
        if let previous { pendingLatestFrom = previous }
        let text = text, baseline = baseline, latestFrom = pendingLatestFrom, currentLatest = latestChanges
        let bookmarks = bookmarks, bookmarkText = bookmarkText
        renderTask?.cancel()
        renderTask = Task { [weak self] in
            if let delay { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            let derived = await Task.detached(priority: .userInitiated) {
                DerivedContent(text: text, baseline: baseline, latestFrom: latestFrom, currentLatest: currentLatest,
                               bookmarks: bookmarks, bookmarkText: bookmarkText)
            }.value
            guard let self, !Task.isCancelled, self.text == text else { return }
            self.apply(derived, text: text, fromExternal: latestFrom != nil, bookmarks: bookmarks, bookmarkText: bookmarkText)
            self.renderTask = nil
        }
    }

    private func apply(_ derived: DerivedContent, text: String, fromExternal: Bool, bookmarks: [Bookmark], bookmarkText: String) {
        rendered = derived.rendered
        renderedText = text
        hasRendered = true
        changes = derived.changes
        latestChanges = derived.latest
        if derived.items != changeItems { changeItems = derived.items }
        if fromExternal {
            pendingLatestFrom = nil
            jumpToLatestFirst = !derived.latest.isEmpty
        }
        // 作っている間に付箋を付け外ししていたら、その付箋を優先する（次の作り直しで追従する）
        if let updated = derived.bookmarks, self.bookmarks == bookmarks, self.bookmarkText == bookmarkText {
            self.bookmarkText = text
            if updated != self.bookmarks {
                self.bookmarks = updated
                bookmarkStore.save(updated, for: url)
            }
        }
        if let fragment = pendingFragment {
            pendingFragment = nil
            reveal(fragment: fragment)
        }
    }

    /// サイドバーの「変更」欄のクリック。⌘[ で戻れ、続けて ⌘J ／ ⇧⌘J を押すとここから次（前）へ進む。
    func goToChange(line: Int) {
        recordJump()
        jumpToLatestFirst = false
        lastJump = (line, nil)
        switch mode {
        case .preview: preview?.jump(toLine: line)
        case .editor: editor?.jump(toLine: line)
        }
    }

    /// 本文が変わっていたら、付箋を新しい行番号へ追従させる（外部更新・自分の編集の両方）。
    private func updateBookmarks() {
        guard text != bookmarkText else { return }
        let updated = Bookmarks.remap(bookmarks, from: bookmarkText, to: text)
        bookmarkText = text
        guard updated != bookmarks else { return }
        bookmarks = updated
        bookmarkStore.save(updated, for: url)
    }

    // MARK: スクロール位置

    /// 見出し一覧のクリック。
    func selectHeading(line: Int) {
        recordJump()
        activeHeadingLine = line
        scrollToHeading(line: line)
    }

    /// ほかの文書のリンク（`other.md#見出し`）の見出しへ移動する。見つからなければ開くだけ。
    func reveal(fragment: String) {
        guard renderedText == text else {
            pendingFragment = fragment
            return
        }
        guard let line = Markdown.headingLine(forFragment: fragment, anchors: rendered.anchors) else { return }
        activeHeadingLine = line
        switch mode {
        case .preview where preview?.hasShownDocument == true:
            recordJump()
            preview?.jump(toLine: line)
        case .editor where editor != nil:
            recordJump()
            editor?.jump(toLine: line)
        default:
            // 開いたばかりでまだ描いていない。最初の描画で戻す位置（前回の位置）の代わりにこの見出しを出す。
            scrollPosition = ScrollPosition(line: line, endLine: line)
        }
    }

    func scrollToHeading(line: Int) {
        switch mode {
        case .preview: preview?.scroll(toLine: line)
        case .editor: editor?.jump(toLine: line)
        }
    }

    // MARK: 戻る・進む

    /// 移動する前の位置を「戻る」の履歴に積む（直前と同じ位置なら積まない）。新しく移動したら「進む」の履歴は捨てる。
    func recordJump() {
        if backStack.last != scrollPosition { backStack.append(scrollPosition) }
        if backStack.count > 100 { backStack.removeFirst() }
        forwardStack.removeAll()
    }

    /// ⌘[：移動する前の位置へ戻る。
    func goBack() {
        guard let position = backStack.popLast() else {
            NSSound.beep()
            return
        }
        forwardStack.append(scrollPosition)
        show(position)
    }

    /// ⌘]：戻る前の位置へ進む。
    func goForward() {
        guard let position = forwardStack.popLast() else {
            NSSound.beep()
            return
        }
        backStack.append(scrollPosition)
        show(position)
    }

    // MARK: トラックパッド・マウスでの戻る／進む

    /// 本文（プレビューかエディタ）の上か。サイドバーやバーの上では戻る／進むにしない。
    func isContent(_ view: NSView?) -> Bool {
        guard let view else { return false }
        return preview.map { view.isDescendant(of: $0.webView) } == true
            || editor.map { view.isDescendant(of: $0.scrollView) } == true
    }

    /// トラックパッドの2本指の横スワイプ（システム設定の「ページ間をスワイプ」）。スクロールのイベントを自分で数える。
    /// - 指を置いてから少し動いて横向きと分かり、その向きに戻れる／進めて、マウスの下に横にスクロールできる表・コードが
    ///   無い時だけスワイプにする（表の上では端まで行っていても戻らない）。以後このジェスチャーのスクロールは本文に渡さない。
    /// - 矢印は指の動いた量だけ出し（慣性では動かさない）、指を離した時に `swipeDistance` 以上動いていれば戻る／進む。
    ///   AppKit の trackSwipeEvent は指を離した後も慣性で動き続けて勝手に決まるので使わない。
    /// スクロールを本文に渡さない時は true。
    func handleSwipeScroll(_ event: NSEvent) -> Bool {
        // 指を離した後の慣性のスクロールは、スワイプした時だけ捨てる
        if !event.momentumPhase.isEmpty { return swallowsMomentum }
        guard NSEvent.isSwipeTrackingFromScrollEventsEnabled else { return false }
        switch event.phase {
        case .began:
            swipe = .pending(.zero)
            swallowsMomentum = false
            return false
        case .changed:
            switch swipe {
            case .pending(var moved):
                moved.width += event.scrollingDeltaX
                moved.height += event.scrollingDeltaY
                swipe = .pending(moved)
                guard abs(moved.width) + abs(moved.height) >= 8 else { return false }
                // スクロールの量が正なら、左へスクロールしようとしている（左の端を越えた先＝戻る）
                let back = moved.width > 0
                let overTable = mode == .preview && preview?.isOverHorizontalScroll == true
                guard abs(moved.width) > abs(moved.height) * 2, !overTable,
                      back ? !backStack.isEmpty : !forwardStack.isEmpty else {
                    swipe = nil
                    return false
                }
                swipe = .active(back: back, distance: abs(moved.width))
            case .active(let back, let distance):
                swipe = .active(back: back, distance: max(0, distance + (back ? 1 : -1) * event.scrollingDeltaX))
            case nil:
                return false
            }
            if case .active(let back, let distance) = swipe {
                swipeIndicator = SwipeIndicator(back: back, amount: min(1, distance / Self.swipeDistance))
            }
            return true
        case .ended, .cancelled:
            defer { swipe = nil }
            guard case .active(let back, let distance) = swipe else { return false }
            swipeIndicator = nil
            swallowsMomentum = true
            if event.phase == .ended && distance >= Self.swipeDistance { back ? goBack() : goForward() }
            return true
        default:
            return false
        }
    }

    /// 戻る／進むに必要な指の移動量（ポイント）。矢印はここで出切って止まる。
    private static let swipeDistance: CGFloat = 110

    private enum SwipeState {
        /// 指を置いた。向きが決まるまで動いた量を貯める
        case pending(CGSize)
        /// スワイプ中。distance はその向きに動いた量
        case active(back: Bool, distance: CGFloat)
    }

    private func show(_ position: ScrollPosition) {
        lastJump = nil  // 戻った位置から ⌘J で探し直す
        switch mode {
        case .preview: preview?.show(position)
        case .editor: editor?.show(position)
        }
    }

    /// 表示中のビューからだけ受け付ける（隠れているビューのスクロールで上書きしない）。
    func updateScrollPosition(_ position: ScrollPosition, from source: ViewMode) {
        guard source == mode else { return }
        scrollPosition = position
        if lastJump != nil && lastJump?.position == nil { lastJump?.position = position }
        // 通知はスクロール中に頻繁に来るので、保存は止まってからまとめて行う（閉じる時にも保存する）
        saveScrollTask?.cancel()
        saveScrollTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, !Task.isCancelled else { return }
            ScrollMemory.save(self.scrollPosition, for: self.url)
        }
        let heading = rendered.outline.last { $0.line <= position.line }?.line
        if heading != activeHeadingLine { activeHeadingLine = heading }
    }

    // MARK: 読み込み

    /// これより大きい文書は開かない（描画がメインスレッドで 1MB あたり約 0.5 秒かかるため）。
    /// Finder の表示（1000 単位）とそろえる。
    nonisolated static let maxFileSize: Int64 = 10_000_000

    /// UTF-8（BOM は除去）→ Shift_JIS の順に試す。改行は LF に正規化する。
    nonisolated static func readText(at url: URL) throws -> (String, FileFormat) {
        try TextFile.decode(try Data(regularFileAt: url, limit: maxFileSize))
    }
}

/// 画面上部に見えている要素の行範囲と、その要素内でのスクロール割合。
/// 本文から作るもの。メインスレッドの外で作る。
struct DerivedContent: Sendable {
    let rendered: RenderedMarkdown
    let changes: LineChanges
    let latest: LineChanges
    let items: [ChangeItem]
    /// 付箋を追従させた結果（付箋の元の内容と同じなら nil）
    let bookmarks: [Bookmark]?

    init(text: String, baseline: String, latestFrom: String?, currentLatest: LineChanges,
         bookmarks: [Bookmark], bookmarkText: String) {
        rendered = Markdown.render(text)
        changes = LineDiff.changes(from: baseline, to: text)
        latest = latestFrom.map { LineDiff.changes(from: $0, to: text) } ?? currentLatest
        items = changes.isEmpty ? [] : changes.items(in: text.split(separator: "\n", omittingEmptySubsequences: false), latest: latest)
        self.bookmarks = bookmarkText == text ? nil : Bookmarks.remap(bookmarks, from: bookmarkText, to: text)
    }
}

struct SwipeIndicator: Equatable {
    var back: Bool
    /// 0〜1（1 で端から出切る）
    var amount: Double
}

struct ScrollPosition: Equatable {
    var line = 1
    var endLine = 1
    var ratio = 0.0

    func contains(_ line: Int) -> Bool { (self.line...max(self.line, endLine)).contains(line) }
}

/// 「確認済み」の基準の写しを、開いているタブの文書の分だけ Application Support に保存する（ファイルパスごとに1つ。本文の内部表現＝LF のまま）。
/// 読み書きと掃除はメインスレッドの外で、頼んだ順に行う（開く・閉じるが続いても、消した後に古い写しを読まないように）。
struct BaselineStore: Sendable {
    /// これより大きい基準は保存しない（開いているタブの数だけ写しを持つので、大きな文書でディスクを使いすぎないように）。
    /// Finder の表示（1000 単位）とそろえる。
    static let maxSize = 1_000_000

    static let shared = BaselineStore(directory: URL.applicationSupportDirectory
        .appending(path: Bundle.main.bundleIdentifier ?? "MDYomitoki")
        .appending(path: "Baselines"))

    let directory: URL
    private let queue = DispatchQueue(label: "jp.efukan.mdyomitoki.baselines", qos: .userInitiated)

    init(directory: URL) {
        self.directory = directory
    }

    static func canStore(_ text: String) -> Bool {
        text.utf8.count <= maxSize
    }

    /// 長いパスでも名前の上限に収まり、パスの文字をそのまま名前に残さないよう、ハッシュにする。
    /// 拡張子を付けない（Spotlight が本文を調べないように）。
    func fileURL(for path: String) -> URL {
        let hash = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: hash)
    }

    /// 無ければ、壊れていれば（大きすぎる・UTF-8 でない）nil。
    func load(for path: String) async -> String? {
        let url = fileURL(for: path)
        return await withCheckedContinuation { continuation in
            queue.async {
                let data = try? Data(regularFileAt: url, limit: Int64(Self.maxSize))
                continuation.resume(returning: data.flatMap { String(data: $0, encoding: .utf8) })
            }
        }
    }

    /// 上限を超える基準は保存せず、前の写しも消す（次に開いた時は、確認済みにする前の古い基準ではなく開いた時点を基準にする）。
    func save(_ text: String, for path: String) {
        let url = fileURL(for: path), directory = directory
        queue.async {
            guard Self.canStore(text) else {
                try? FileManager.default.removeItem(at: url)
                return
            }
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // 書いている途中で落ちても、半端な基準を残さない
            try? Data(text.utf8).write(to: url, options: .atomic)
        }
    }

    /// paths（タブの記録に残っているファイル）以外の写しを消す。
    func removeAll(except paths: some Sequence<String>) {
        let keep = Set(paths.map { fileURL(for: $0).lastPathComponent })
        let directory = directory
        queue.async {
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            for file in files where !keep.contains(file.lastPathComponent) {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    /// 頼んだ読み書きが終わるまで待つ（終了する時に、書きかけのまま落ちないように）。
    func waitUntilFinished() {
        queue.sync {}
    }
}

/// ファイルパスごとのスクロール位置を UserDefaults に保存する（最近使った 200 件まで）。
enum ScrollMemory {
    private static let key = "scrollPositions"
    private static let limit = 200

    static func load(for url: URL) -> ScrollPosition? {
        guard let entry = all()[url.path], entry.count >= 2 else { return nil }
        return ScrollPosition(line: Int(entry[0]), endLine: Int(entry[0]), ratio: entry[1])
    }

    static func save(_ position: ScrollPosition, for url: URL) {
        var entries = all()
        entries[url.path] = [Double(position.line), position.ratio, Date().timeIntervalSince1970]
        if entries.count > limit {
            let oldest = entries.sorted { ($0.value.last ?? 0) < ($1.value.last ?? 0) }.prefix(entries.count - limit)
            for (path, _) in oldest { entries[path] = nil }
        }
        UserDefaults.standard.set(entries, forKey: key)
    }

    private static func all() -> [String: [Double]] {
        UserDefaults.standard.dictionary(forKey: key) as? [String: [Double]] ?? [:]
    }
}
