import Foundation
import Testing
@testable import MDYomitoki

struct BookmarksTests {
    private func bookmark(_ line: Int, in text: String, memo: String? = nil) -> Bookmark {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        return Bookmark(line: line, snippet: Bookmarks.snippet(of: lines[line - 1]), memo: memo)
    }

    @Test func snippetStripsMarkdownSyntax() {
        #expect(Bookmarks.snippet(of: "### 概要") == "概要")
        #expect(Bookmarks.snippet(of: "  - [x] **完了**した") == "完了した")
        #expect(Bookmarks.snippet(of: "> 1. `code` と ~~消し~~") == "code と 消し")
        #expect(Bookmarks.snippet(of: "| 項目 | 値 |") == "項目 値")
        #expect(Bookmarks.snippet(of: "snake_case") == "snake_case")
        #expect(Bookmarks.snippet(of: String(repeating: "あ", count: 50)).count == 30)
    }

    @Test func followsInsertionAbove() {
        let old = "# A\n本文\n## B"
        let new = "# 追加\n\n# A\n本文\n## B"
        let result = Bookmarks.remap([bookmark(3, in: old)], from: old, to: new)
        #expect(result.map(\.line) == [5])
    }

    @Test func duplicateTextFollowsTheSameLineNotTheFirstMatch() {
        // 「### 概要」が2つある。2つ目に付けた付箋は、上に行が増えても2つ目を指し続ける。
        let old = "### 概要\na\n### 概要\nb"
        let new = "前書き\n### 概要\na\n### 概要\nb"
        let result = Bookmarks.remap([bookmark(3, in: old)], from: old, to: new)
        #expect(result.map(\.line) == [4])
    }

    @Test func movedLinePicksNearestMatchAmongNewLines() {
        // 付箋の行が別の場所へ移動した（削除＋挿入）。変わっていない同じ文面の行ではなく、新しく入った行を選ぶ。
        let old = "### 概要\nx\n### 詳細\ny\n### 概要\nz"
        let new = "### 概要\nx\ny\n### 概要\nz\n### 詳細"
        let result = Bookmarks.remap([bookmark(3, in: old)], from: old, to: new)
        #expect(result.map(\.line) == [6])
        #expect(result.first?.snippet == "詳細")
    }

    @Test func editedLineKeepsItsPosition() {
        let old = "a\nb\n古い文\nc"
        let new = "a\nb\n新しい文\nc"
        let result = Bookmarks.remap([bookmark(3, in: old)], from: old, to: new)
        #expect(result.map(\.line) == [3])
        #expect(result.map(\.snippet) == ["新しい文"])
    }

    @Test func deletedLineFallsBackToEstimatedPosition() {
        let old = "a\nb\nc\nd"
        let new = "a\nd"
        #expect(Bookmarks.remap([bookmark(3, in: old)], from: old, to: new).map(\.line) == [2])
        // 末尾を消した場合は最終行に収める
        #expect(Bookmarks.remap([bookmark(4, in: old)], from: old, to: "a").map(\.line) == [1])
    }

    @Test func bookmarksCollapsingOntoOneLineAreMerged() {
        let old = "a\nb\nc\nd"
        let result = Bookmarks.remap([bookmark(2, in: old), bookmark(3, in: old)], from: old, to: "a\nd")
        #expect(result.count == 1)
    }

    @Test func relocateFindsNearestLineWithSameSnippet() {
        // 前回閉じた後に書き換えられていた（元の内容は無い）。
        let stored = [Bookmark(line: 2, snippet: "概要"), Bookmark(line: 9, snippet: "消えた行")]
        let text = "x\ny\n### 概要\nz\n### 概要"
        #expect(Bookmarks.relocate(stored, in: text).map(\.line) == [3, 5])
    }

    // MARK: メモ

    @Test func memoFollowsTheBookmarkHoweverItMoves() {
        let old = "a\nb\n古い文\nc\n### 詳細\nd"
        // 上に行が増えた・行が書き換えられた・別の場所へ移った・行が消えた
        for (line, new) in [(3, "x\na\nb\n古い文\nc\n### 詳細\nd"), (3, "a\nb\n新しい文\nc\n### 詳細\nd"),
                            (5, "### 詳細\na\nb\n古い文\nc\nd"), (3, "a\nb\nc\n### 詳細\nd")] {
            let original = bookmark(line, in: old, memo: "直す")
            let result = Bookmarks.remap([original], from: old, to: new)
            #expect(result.map(\.memo) == ["直す"])
            #expect(result.map(\.id) == [original.id])  // 入力欄を閉じないための目印も変わらない
        }
    }

    @Test func memoSurvivesRelocation() {
        let stored = [Bookmark(line: 1, snippet: "x", memo: "そのまま"), Bookmark(line: 2, snippet: "概要", memo: "移る"),
                      Bookmark(line: 9, snippet: "消えた行", memo: "末尾へ")]
        let result = Bookmarks.relocate(stored, in: "x\ny\n### 概要\nz")
        #expect(result.map(\.line) == [1, 3, 4])
        #expect(result.map(\.memo) == ["そのまま", "移る", "末尾へ"])
    }

    @Test func memosAreJoinedWhenBookmarksCollapse() {
        let old = "a\nb\nc\nd"
        func collapse(_ first: String?, _ second: String?) -> [String?] {
            Bookmarks.remap([bookmark(2, in: old, memo: first), bookmark(3, in: old, memo: second)], from: old, to: "a\nd").map(\.memo)
        }
        #expect(collapse("一つ目", "二つ目") == ["一つ目\n二つ目"])
        #expect(collapse(nil, "二つ目") == ["二つ目"])
        #expect(collapse("一つ目", nil) == ["一つ目"])
        #expect(collapse(nil, nil) == [nil])
    }

    // MARK: 直し依頼と場所

    @Test func fixRequestListsOnlyBookmarksWithMemosInLineOrder() {
        let text = "# 題\n\n  **第三条**の規定\n| 期限 | 三月 |"
        let bookmarks = [bookmark(4, in: text, memo: "要綱と違う\n第5条に合わせて"), bookmark(1, in: text),
                         bookmark(3, in: text, memo: "第四条では？"), bookmark(2, in: text, memo: "ここに前文")]
        #expect(Bookmarks.fixRequest(for: bookmarks, in: text, path: "docs/spec.md") == """
        docs/spec.md の直してほしい所（3件。行番号がずれていたら「」の引用で探してください）

        1. 2行目（空行）
           ここに前文
        2. 3行目「**第三条**の規定」
           第四条では？
        3. 4行目「| 期限 | 三月 |」
           要綱と違う
           第5条に合わせて

        """)
        #expect(Bookmarks.fixRequest(for: [bookmark(1, in: text)], in: text, path: "a.md") == nil)
    }

    @Test func fixRequestShortensLongQuotes() throws {
        let text = String(repeating: "あ", count: 81)
        let request = try #require(Bookmarks.fixRequest(for: [bookmark(1, in: text, memo: "長い")], in: text, path: "a.md"))
        #expect(request.contains("「" + String(repeating: "あ", count: 80) + "…」"))
    }

    @Test func locationShowsOneLineOrRange() {
        #expect(Bookmarks.location(path: "docs/spec.md", lines: 12...12) == "docs/spec.md:12")
        #expect(Bookmarks.location(path: "docs/spec.md", lines: 40...45) == "docs/spec.md:40-45")
    }
}

/// 保存。アプリの保存データに触らないよう、テストごとに別の入れ物を使う。
@MainActor
struct BookmarkStoreTests {
    private func withStore(_ body: @MainActor (BookmarkStore) async throws -> Void) async throws {
        let suite = "bookmark-tests-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try await body(BookmarkStore(defaults: defaults))
    }

    private func withModel(_ content: String, _ body: @MainActor (DocumentModel, URL, BookmarkStore) async throws -> Void) async throws {
        try await withStore { store in
            try await withDocument(content, bookmarkStore: store) { model, url in try await body(model, url, store) }
        }
    }

    @Test func readsDataSavedBeforeMemosExisted() async throws {
        try await withStore { store in
            let old = #"{"/a.md":{"bookmarks":[{"line":3,"snippet":"概要"}],"updated":0}}"#
            store.defaults.set(Data(old.utf8), forKey: "bookmarks")
            let loaded = store.load(for: URL(fileURLWithPath: "/a.md"))
            #expect(loaded.map(\.line) == [3])
            #expect(loaded.map(\.snippet) == ["概要"])
            #expect(loaded.map(\.memo) == [nil])
        }
    }

    @Test func filesWithMemosAreDroppedLast() {
        func entry(_ age: Int, memo: String? = nil) -> BookmarkStore.Entry {
            .init(bookmarks: [Bookmark(line: 1, snippet: "a", memo: memo)], updated: Date(timeIntervalSince1970: Double(-age)))
        }
        var entries = ["memo": entry(10_000, memo: "残す"), "new": entry(20_000)]
        for index in 0..<BookmarkStore.limit { entries["\(index)"] = entry(index) }
        let trimmed = BookmarkStore.trimmed(entries, keeping: "new")
        #expect(trimmed.count == BookmarkStore.limit)
        #expect(trimmed["memo"] != nil)  // 一番古くても、メモがあれば残す
        #expect(trimmed["new"] != nil)   // 今保存したものは残す
        #expect(trimmed["199"] == nil && trimmed["198"] == nil && trimmed["197"] != nil)
    }

    @Test func memoIsSavedAndClearedWithoutTouchingTheDocument() async throws {
        try await withModel("a\nb\n") { model, url, store in
            model.toggleBookmark(lines: [2])
            let id = try #require(model.bookmarks.first?.id)
            model.setMemo("  直す\n", for: id)
            #expect(model.bookmarks.first?.memo == "直す")
            #expect(store.load(for: url).map(\.memo) == ["直す"])
            #expect(try String(contentsOf: url, encoding: .utf8) == "a\nb\n")
            #expect(!model.isDirty)
            model.setMemo(" ", for: id)
            #expect(store.load(for: url).map(\.memo) == [nil])
        }
    }

    /// メモを書いている間に AI が上に行を足しても、同じ付箋に入る。
    @Test func memoGoesToTheSameBookmarkAfterAnExternalUpdate() async throws {
        try await withModel("a\nb\n") { model, url, store in
            model.toggleBookmark(lines: [2])
            let id = try #require(model.bookmarks.first?.id)
            model.setMemo("途中", for: id)
            try Data("x\ny\na\nb\n".utf8).write(to: url)
            model.reloadFromDisk()
            model.setMemo("途中まで書いた", for: id)
            try await waitUntil { model.hasRendered && model.marksAreCurrent }
            #expect(model.bookmarks.map(\.line) == [4])
            #expect(store.load(for: url).map(\.memo) == ["途中まで書いた"])
        }
    }

    @Test func removingABookmarkWithAMemoAsksFirst() async throws {
        try await withModel("a\nb\nc\n") { model, _, _ in
            var asked: [Int] = []
            model.confirmRemovingMemos = { asked.append($0); return false }
            model.toggleBookmark(lines: [1])
            model.toggleBookmark(lines: [1])
            #expect(model.bookmarks.isEmpty && asked.isEmpty)  // メモが無ければ聞かない

            model.toggleBookmark(lines: [2])
            let id = try #require(model.bookmarks.first?.id)
            model.setMemo("直す", for: id)
            model.toggleBookmark(lines: [1, 2])
            model.removeBookmark(id)
            #expect(asked == [1, 1])
            #expect(model.bookmarks.map(\.memo) == ["直す"])  // やめたら残る
            model.confirmRemovingMemos = { _ in true }
            model.toggleBookmark(lines: [2])
            #expect(model.bookmarks.isEmpty)
        }
    }

    @Test func fixRequestUsesTheCurrentLineNumbers() async throws {
        try await withModel("a\nb\n") { model, url, _ in
            #expect(await model.fixRequest() == nil)
            model.toggleBookmark(lines: [2])
            model.setMemo("直す", for: try #require(model.bookmarks.first?.id))
            try Data("x\na\nb\n".utf8).write(to: url)
            model.reloadFromDisk()
            // 描き直しを待たずにコピーしても、新しい行番号になる
            let request = try #require(await model.fixRequest())
            #expect(request.contains("1. 3行目「b」\n   直す\n"))
            #expect(request.hasPrefix(url.path))  // プロジェクトの外なので絶対パス
        }
    }
}
