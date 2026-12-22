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

    @Test func lineEndingChangedOutsideIsKeptOnSave() async throws {
        try await withDocument("\u{FEFF}- [ ] a\r\n- [ ] b\r\n") { model, url in
            try write("- [ ] a\n- [ ] b\n", to: url)
            model.reloadFromDisk()
            model.toggleTask(line: 1)
            #expect(try contents(of: url) == "- [x] a\n- [ ] b\n")
        }
    }
}
