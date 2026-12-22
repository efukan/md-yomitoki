import AppKit
import Testing
@testable import MDYomitoki

/// プレビューの変更の印が正しい要素に付き、大きな文書でも待たされないこと。実際のプレビューで確かめる。
@MainActor
struct PreviewMarksTests {
    @Test func marksGoToTheDeepestElementThatOwnsTheLine() async throws {
        let source = """
        - 親[^1]
          - 子

        [^1]: 脚注

        | a |
        |---|
        | 1 |
        """
        try await withDocument(source) { model, _ in
            try await waitUntil { model.hasRendered }
            let preview = PreviewView.Coordinator(model: model)
            defer { preview.tearDown() }
            preview.update(html: model.rendered.html, marks: PreviewMarks())
            try await waitUntil { preview.isDrawn }

            @MainActor func marked(_ changes: LineChanges, _ selector: String) async throws -> String {
                preview.update(html: model.rendered.html, marks: PreviewMarks(changes: changes))
                let script = """
                [...document.querySelectorAll('\(selector)')]
                    .map((el) => el.tagName + parseInt(el.dataset.sourcepos)).join(' ')
                """
                return try #require(try await preview.webView.evaluateJavaScript(script) as? String)
            }
            // 子の行は子の項目だけ。親の行は、子が受け持たないので親の項目に付く
            #expect(try await marked(LineChanges(changed: [2...2]), ".chg") == "LI2")
            #expect(try await marked(LineChanges(changed: [1...1]), ".chg") == "LI1")
            #expect(try await marked(LineChanges(changed: [8...8]), ".chg") == "TD8")
            // 脚注は HTML の末尾に出る。削除の印は、行番号の近い脚注ではなく、文書順で先にある表の行に付く
            #expect(try await marked(LineChanges(deletedBefore: [3]), ".del-before") == "TR6")
        }
    }

    /// 全部の行が変わり、削除も多い更新。印を付ける処理が行数の2乗だと数十秒かかった。
    @Test func markingALargeDocumentDoesNotStall() async throws {
        let count = 10_000
        let source = (1...count).map { "- 項目 \($0)" }.joined(separator: "\n")
        let odd = Array(stride(from: 1, through: count, by: 2))
        let changes = LineChanges(
            changed: [1...count], deletedBefore: odd,
            removed: Dictionary(uniqueKeysWithValues: odd.map { ($0, RemovedLines(["x"])) }))
        try await withDocument(source) { model, _ in
            try await waitUntil { model.hasRendered }
            let preview = PreviewView.Coordinator(model: model)
            defer { preview.tearDown() }
            preview.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)

            let start = ContinuousClock.now
            preview.update(html: model.rendered.html, marks: PreviewMarks(changes: changes))
            while !preview.isDrawn, ContinuousClock.now - start < .seconds(60) {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(preview.isDrawn)
            #expect(ContinuousClock.now - start < .seconds(8))
            let marked = "document.querySelectorAll('li.chg').length + ',' + document.querySelectorAll('.cdl').length"
            #expect(try await preview.webView.evaluateJavaScript(marked) as? String == "10000,5000")
        }
    }
}
