import Foundation
import Testing
@testable import MDYomitoki

/// 保存でディスクの内容を壊さないこと。一時ファイルを実際に開いて、外から書き換える。
@MainActor
struct DocumentSaveTests {
    /// 一時ファイルに書いて開く。テストはアプリと同じ保存データを使うので、基準の写しは後で消す。
    private func withDocument(_ content: String, _ body: (DocumentModel, URL) async throws -> Void) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".md")
        try Data(content.utf8).write(to: url)
        let model = DocumentModel(url: url)
        defer {
            BaselineStore.shared.waitUntilFinished()
            try? FileManager.default.removeItem(at: BaselineStore.shared.fileURL(for: url.path))
            try? FileManager.default.removeItem(at: url)
        }
        model.load()
        try await body(model, url)
    }

    private func contents(of url: URL) throws -> String {
        String(decoding: try Data(contentsOf: url), as: UTF8.self)
    }

    /// 監視の知らせより先に呼べるよう、待たずに書き換える。
    private func write(_ content: String, to url: URL) throws {
        try Data(content.utf8).write(to: url)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }

    @Test func toggleDoesNotOverwriteAnUpdateNotYetNoticed() async throws {
        try await withDocument("- [ ] a\n") { model, url in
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
            try write("- [ ] a\n- [ ] b\n", to: url)
            model.toggleTask(line: 1)
            #expect(try contents(of: url) == "- [x] a\n- [ ] b\n")
        }
    }

    @Test func lineEndingChangedOutsideIsKeptOnSave() async throws {
        try await withDocument("\u{FEFF}- [ ] a\r\n- [ ] b\r\n") { model, url in
            try write("- [ ] a\n- [ ] b\n", to: url)
            model.reloadFromDisk()
            model.toggleTask(line: 1)
            #expect(try contents(of: url) == "- [x] a\n- [ ] b\n")
        }
    }
}
