import AppKit
import Testing
@testable import MDYomitoki

/// プレビューの検索が、画面に出ない文字に一致しないこと。実際のプレビューで確かめる。
@MainActor
struct PreviewSearchTests {
    private let source = """
    ---
    title: かくし
    ---

    本文 $a_{q}+q$

    ```mermaid
    graph TD; A-->B
    ```

    <details><summary>開く前</summary>

    折りたたみの中

    </details>
    """

    @Test func searchSeesOnlyWhatCanBeShown() async throws {
        try await withDocument(source) { model, _ in
            try await waitUntil { model.hasRendered }
            let preview = PreviewView.Coordinator(model: model)
            defer { preview.tearDown() }
            preview.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
            preview.update(html: model.rendered.html, marks: model.marks)
            try await waitUntil { preview.isDrawn }

            @MainActor func js(_ script: String) async throws -> Int {
                try #require(try await preview.webView.evaluateJavaScript(script) as? Int)
            }
            // KaTeX と Mermaid は後から描かれる
            let drawn = "document.querySelectorAll('.katex-mathml').length && document.querySelectorAll('pre svg style').length"
            for _ in 0..<1000 {
                if try await js("\(drawn) ? 1 : 0") == 1 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(try await js("\(drawn) ? 1 : 0") == 1)

            let text = try #require(await preview.searchText())
            #expect(text.components(separatedBy: "q").count - 1 == 2)  // 見えている式の q だけ
            #expect(!text.contains("fill:"))  // 図の中の CSS
            #expect(text.components(separatedBy: "title").count - 1 == 1)  // 項目名の写しは数えない

            let openFrontMatter = "document.querySelector('details.front-matter').open ? 1 : 0"
            let openBlock = "document.querySelector('details:not(.front-matter)').open ? 1 : 0"
            @MainActor func highlight(_ word: String) async {
                await preview.highlightSearch([(text as NSString).range(of: word)], current: nil)
            }
            await highlight("開く前")  // summary は閉じたまま見える
            #expect(try await js(openBlock) == 0)
            await highlight("折りたたみの中")
            #expect(try await js(openBlock) == 1)
            #expect(try await js(openFrontMatter) == 0)
            await highlight("かくし")
            #expect(try await js(openFrontMatter) == 1)
        }
    }
}
