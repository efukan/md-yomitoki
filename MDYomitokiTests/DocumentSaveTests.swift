import Foundation
import Testing
@testable import MDYomitoki

@MainActor
/// 一時ファイルに書いて開く。テストはアプリと同じ保存データを使うので、基準の写しは後で消す。
func withDocument(_ content: String, bookmarkStore: BookmarkStore = BookmarkStore(), _ body: @MainActor (DocumentModel, URL) async throws -> Void) async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".md")
    try Data(content.utf8).write(to: url)
    let model = DocumentModel(url: url, bookmarkStore: bookmarkStore)
    defer {
        BaselineStore.shared.waitUntilFinished()
        try? FileManager.default.removeItem(at: BaselineStore.shared.fileURL(for: url.path))
        try? FileManager.default.removeItem(at: url)
    }
    model.load()
    try await body(model, url)
}

@MainActor
func waitUntil(_ condition: () -> Bool) async throws {
    for _ in 0..<500 where !condition() {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(condition())
}

/// 保存でディスクの内容を壊さないこと。一時ファイルを実際に開いて、外から書き換える。
@MainActor
struct DocumentSaveTests {
    private func contents(of url: URL) throws -> String {
        String(decoding: try Data(contentsOf: url), as: UTF8.self)
    }

    /// 監視の知らせより先に呼べるよう、待たずに書き換える。
    private func write(_ content: String, to url: URL) throws {
        try Data(content.utf8).write(to: url)
    }

    /// 読み込んだ直後と同じく、描画ができるまで待つ（チェックボックスは描画が今の本文のものの時だけ効く）。
    private func waitUntilRendered(_ model: DocumentModel) async throws {
        try await waitUntil { model.hasRendered && model.marksAreCurrent }
    }

    /// 外部更新で上に行が増えた直後は、画面の行番号が古い。同じ行がチェックボックスでも切り替えない。
    @Test func toggleWithAStaleLineNumberChangesNothing() async throws {
        try await withDocument("- [ ] a\n") { model, url in
            try await waitUntilRendered(model)
            try write("- [ ] 足した\n- [ ] a\n", to: url)
            model.reloadFromDisk()
            model.toggleTask(line: 1)
            #expect(model.text == "- [ ] 足した\n- [ ] a\n")
            #expect(try contents(of: url) == "- [ ] 足した\n- [ ] a\n")
        }
    }

    /// アプリの側の描画ができても、画面が描き替わる前に押した分は断る。実際のプレビューで確かめる。
    @Test func clickOnAPreviewNotYetRedrawnChangesNothing() async throws {
        try await withDocument("- [ ] a\n") { model, url in
            try await waitUntilRendered(model)
            let preview = PreviewView.Coordinator(model: model)
            defer { preview.tearDown() }
            preview.update(html: model.rendered.html, marks: model.marks)
            try await waitUntil { preview.isDrawn }

            try write("- [ ] 足した\n- [ ] a\n", to: url)
            model.reloadFromDisk()
            try await waitUntilRendered(model)
            #expect(!preview.isDrawn)
            let click = "document.querySelector('input[type=checkbox]').click()"
            _ = try await preview.webView.evaluateJavaScript(click + "; 0")
            #expect(try contents(of: url) == "- [ ] 足した\n- [ ] a\n")

            preview.update(html: model.rendered.html, marks: model.marks)
            try await waitUntil { preview.isDrawn }
            _ = try await preview.webView.evaluateJavaScript(click + "; 0")
            try await waitUntil { model.text == "- [x] 足した\n- [ ] a\n" }
        }
    }

    @Test func toggleDoesNotOverwriteAnUpdateNotYetNoticed() async throws {
        try await withDocument("- [ ] a\n") { model, url in
            try await waitUntilRendered(model)
            var notices: [String] = []
            model.showNotice = { title, _ in notices.append(title) }
            try write("- [ ] a\n- [ ] AI が足した\n", to: url)
            model.toggleTask(line: 1)
            #expect(try contents(of: url) == "- [ ] a\n- [ ] AI が足した\n")
            #expect(model.text == "- [ ] a\n")
            try await waitUntil { notices.count == 1 }
            #expect(model.text == "- [ ] a\n- [ ] AI が足した\n")
            #expect(!model.isDirty)
        }
    }

    @Test func undoDoesNotOverwriteAnUpdateNotYetNoticed() async throws {
        try await withDocument("- [ ] a\n") { model, url in
            try await waitUntilRendered(model)
            model.showNotice = { _, _ in }
            let undoManager = UndoManager()
            model.undoManager = undoManager
            model.toggleTask(line: 1)
            #expect(try contents(of: url) == "- [x] a\n")
            try write("- [x] a\nAI の行\n", to: url)
            undoManager.undo()
            #expect(try contents(of: url) == "- [x] a\nAI の行\n")
            try await waitUntil { model.text == "- [x] a\nAI の行\n" }
        }
    }

    @Test func saveKeepsAnUpdateNotYetNoticed() async throws {
        try await withDocument("元\n") { model, url in
            model.editorTextDidChange("自分の編集\n")
            try write("AI の内容\n", to: url)
            model.save()
            #expect(try contents(of: url) == "AI の内容\n")
            #expect(model.pendingDiskText == "AI の内容\n")
            #expect(model.isDirty)
            // バナーが出ている間の ⌘S も上書きせず、回数も数え直さない
            model.save()
            #expect(try contents(of: url) == "AI の内容\n")
            #expect(model.externalUpdateCount == 1)
            model.save(overwrite: true)
            #expect(try contents(of: url) == "自分の編集\n")
            #expect(!model.isDirty && model.pendingDiskText == nil)
        }
    }

    @Test func saveDoesNotOverwriteAFileItCannotRead() async throws {
        try await withDocument("元\n") { model, url in
            model.editorTextDidChange("自分の編集\n")
            let huge = Data(count: Int(DocumentModel.maxFileSize) + 1)
            try huge.write(to: url)
            model.save()
            #expect(try Data(contentsOf: url).count == huge.count)
            #expect(model.reloadError != nil && model.isDirty)
        }
    }

    @Test func deletedFileIsRecreatedOnlyByAnExplicitSave() async throws {
        try await withDocument("- [ ] a\n") { model, url in
            try await waitUntilRendered(model)
            try FileManager.default.removeItem(at: url)
            model.toggleTask(line: 1)
            #expect(!FileManager.default.fileExists(atPath: url.path))
            model.editorTextDidChange("自分の編集\n")
            model.save()
            #expect(try contents(of: url) == "自分の編集\n")
        }
    }

    @Test func lineEndingChangedOutsideIsKeptEvenBeforeItIsNoticed() async throws {
        try await withDocument("- [ ] a\r\n- [ ] b\r\n") { model, url in
            try await waitUntilRendered(model)
            try write("- [ ] a\n- [ ] b\n", to: url)
            model.toggleTask(line: 1)
            #expect(try contents(of: url) == "- [x] a\n- [ ] b\n")
        }
    }

    /// 英数字だけ・改行なしの内容からは文字コードや改行コードが分からないので、読み直しても忘れない。
    @Test func formatIsNotForgottenWhenTheContentCannotShowIt() async throws {
        try await withDocument("") { _, url in
            try "日本語\r\n".data(using: .shiftJIS)!.write(to: url)
            let model = DocumentModel(url: url)
            model.load()
            model.editorTextDidChange("abc")
            model.save()
            model.reloadFromDisk()  // 自分の保存でも監視の知らせは届く
            model.editorTextDidChange("あ\nい")
            model.save()
            #expect(try Data(contentsOf: url) == "あ\r\nい".data(using: .shiftJIS))
        }
    }

    @Test func lineEndingChangedOutsideIsKeptOnSave() async throws {
        try await withDocument("\u{FEFF}- [ ] a\r\n- [ ] b\r\n") { model, url in
            try await waitUntilRendered(model)
            try write("- [ ] a\n- [ ] b\n", to: url)
            model.reloadFromDisk()
            model.toggleTask(line: 1)
            #expect(try contents(of: url) == "- [x] a\n- [ ] b\n")
        }
    }
}
