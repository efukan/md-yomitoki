import Foundation

/// 付箋。行番号に加えて行頭の抜粋を持ち、ファイルが書き換えられて行がずれたときの探し直しに使う。
struct Bookmark: Codable, Hashable, Identifiable {
    /// 行が移っても同じ付箋だと分かる目印（メモを書いている間に行がずれても、入力欄を閉じないように）。保存はしない。
    var id = UUID()
    var line: Int
    var snippet: String
    /// 一言メモ（無ければ nil。空の文字列にはしない）。前の版の保存データには無い。
    var memo: String?

    private enum CodingKeys: String, CodingKey { case line, snippet, memo }
}

enum Bookmarks {
    static let snippetLength = 30

    /// 行頭の Markdown 記号（引用・見出し・リスト・チェックボックス）と強調・コードの記号、表の区切りを除いた先頭 30 文字。
    static func snippet(of line: some StringProtocol) -> String {
        var text = String(line)
            .replacingOccurrences(of: #"^\s*(?:>\s*)*(?:#{1,6}\s+|[-*+]\s+(?:\[[ xX]\]\s+)?|\d{1,9}[.)]\s+)?"#,
                                  with: "", options: .regularExpression)
            .replacingOccurrences(of: #"[*`~]+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s*\|\s*"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        text = text.trimmingCharacters(in: .whitespaces)
        return String(text.prefix(snippetLength))
    }

    /// old → new の書き換えに付箋を追従させる。
    /// 1. 付箋の行が書き換えられていなければ、行単位の差分でそのまま新しい行番号へ移す（同じ文面の行が複数あっても迷わない）。
    /// 2. 付箋の行自体が書き換えられた・移動した場合は、新しく入った行から同じ抜粋の行を探し、
    ///    前後の変わっていない行から推定した位置に一番近いものを選ぶ。見つからなければ推定した位置に置く。
    static func remap(_ bookmarks: [Bookmark], from old: String, to new: String) -> [Bookmark] {
        guard !bookmarks.isEmpty, old != new else { return bookmarks }
        let oldLines = old.split(separator: "\n", omittingEmptySubsequences: false)
        let newLines = new.split(separator: "\n", omittingEmptySubsequences: false)
        let map = LineDiff.lineMap(from: oldLines, to: newLines)
        let matched = Set(map.compactMap { $0 })

        return deduplicated(bookmarks.map { bookmark in
            let index = bookmark.line - 1
            if map.indices.contains(index), let target = map[index] {
                return moved(bookmark, to: target, in: newLines)
            }
            // 直前の変わっていない行からの距離で推定する
            let previous = (0..<min(index, map.count)).last { map[$0] != nil }
            let estimate = previous.map { map[$0]! + (index - $0) } ?? index
            let around = min(max(estimate, 0), newLines.count - 1)
            let target = nearest(bookmark.snippet, around: around, in: newLines) { !matched.contains($0) } ?? around
            return moved(bookmark, to: target, in: newLines)
        })
    }

    /// 前回閉じた後に書き換えられていた場合（元の内容は無い）。行の抜粋が合わなければ、同じ抜粋の一番近い行へ移す。
    static func relocate(_ bookmarks: [Bookmark], in text: String) -> [Bookmark] {
        guard !bookmarks.isEmpty else { return bookmarks }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        return deduplicated(bookmarks.map { bookmark in
            let around = min(max(bookmark.line - 1, 0), lines.count - 1)
            if snippet(of: lines[around]) == bookmark.snippet { return moved(bookmark, to: around, in: lines) }
            let target = nearest(bookmark.snippet, around: around, in: lines) { _ in true } ?? around
            return moved(bookmark, to: target, in: lines)
        })
    }

    /// 行（0 始まり）へ移す。作り直さず、行と抜粋だけを変える（メモと目印を残す）。
    private static func moved(_ bookmark: Bookmark, to index: Int, in lines: [Substring]) -> Bookmark {
        var bookmark = bookmark
        bookmark.line = index + 1
        bookmark.snippet = snippet(of: lines[index])
        return bookmark
    }

    /// around から上下に広げながら、抜粋が一致する行を探す（同じ距離なら上を優先）。
    private static func nearest(_ snippet: String, around: Int, in lines: [Substring], where allowed: (Int) -> Bool) -> Int? {
        guard !snippet.isEmpty else { return nil }
        for distance in 0..<lines.count {
            for index in distance == 0 ? [around] : [around - distance, around + distance]
            where lines.indices.contains(index) && allowed(index) && Self.snippet(of: lines[index]) == snippet {
                return index
            }
            if around - distance < 0 && around + distance >= lines.count { break }
        }
        return nil
    }

    /// 同じ行に寄った付箋は1つにまとめ（メモは改行でつなげる）、行順に並べる。
    private static func deduplicated(_ bookmarks: [Bookmark]) -> [Bookmark] {
        var result: [Bookmark] = []
        for bookmark in bookmarks.sorted(by: { $0.line < $1.line }) {
            guard let last = result.last, last.line == bookmark.line else {
                result.append(bookmark)
                continue
            }
            let memos = [last.memo, bookmark.memo].compactMap { $0 }
            result[result.count - 1].memo = memos.isEmpty ? nil : memos.joined(separator: "\n")
        }
        return result
    }

    // MARK: 直し依頼と場所

    static let quoteLength = 80

    /// メモのある付箋を行順に並べた「直し依頼」。メモが1つも無ければ nil。
    /// 引用は記号を除かない原文にする（受け取った AI がファイルの中を検索して、行がずれていても見つけられるように）。
    static func fixRequest(for bookmarks: [Bookmark], in text: String, path: String) -> String? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let items = bookmarks.filter { $0.memo != nil && lines.indices.contains($0.line - 1) }.sorted { $0.line < $1.line }
        guard !items.isEmpty else { return nil }
        let entries = items.enumerated().map { index, bookmark in
            let number = "\(index + 1). "
            let line = lines[bookmark.line - 1].trimmingCharacters(in: .whitespaces)
            let quote = line.isEmpty ? "（空行）" : "「\(line.prefix(quoteLength))\(line.count > quoteLength ? "…" : "")」"
            // メモの行は番号の後ろにそろえて字下げする（何行あっても、どの指摘のものか分かるように）
            let indent = String(repeating: " ", count: number.count)
            let memo = (bookmark.memo ?? "").split(separator: "\n").map { indent + $0 }.joined(separator: "\n")
            return "\(number)\(bookmark.line)行目\(quote)\n\(memo)"
        }
        let heading = "\(path) の直してほしい所（\(items.count)件。行番号がずれていたら「」の引用で探してください）"
        return heading + "\n\n" + entries.joined(separator: "\n") + "\n"
    }

    /// 「場所をコピー」の形（`docs/spec.md:12`、`docs/spec.md:40-45`）。
    static func location(path: String, lines: ClosedRange<Int>) -> String {
        lines.count == 1 ? "\(path):\(lines.lowerBound)" : "\(path):\(lines.lowerBound)-\(lines.upperBound)"
    }
}

/// ファイルパスごとの付箋を UserDefaults に保存する（最近使った 200 件まで）。メモもここだけに置き、文書には書かない。
struct BookmarkStore {
    static let limit = 200
    private static let key = "bookmarks"

    /// テストは本物の保存データに触らないよう、別の入れ物を渡す。
    var defaults = UserDefaults.standard

    struct Entry: Codable {
        var bookmarks: [Bookmark]
        var updated: Date
    }

    func load(for url: URL) -> [Bookmark] {
        all()[url.path]?.bookmarks ?? []
    }

    func save(_ bookmarks: [Bookmark], for url: URL) {
        var entries = all()
        entries[url.path] = bookmarks.isEmpty ? nil : Entry(bookmarks: bookmarks, updated: Date())
        defaults.set(try? JSONEncoder().encode(Self.trimmed(entries, keeping: url.path)), forKey: Self.key)
    }

    /// 上限を超えた分を消す。書いたメモが黙って消えないよう、メモの無いファイルの古いものから。今保存したファイルは残す。
    static func trimmed(_ entries: [String: Entry], keeping path: String) -> [String: Entry] {
        guard entries.count > limit else { return entries }
        func hasMemo(_ entry: Entry) -> Bool { entry.bookmarks.contains { $0.memo != nil } }
        let removable = entries.filter { $0.key != path }.sorted {
            let (a, b) = (hasMemo($0.value), hasMemo($1.value))
            return a == b ? $0.value.updated < $1.value.updated : !a
        }
        var result = entries
        for (path, _) in removable.prefix(entries.count - limit) { result[path] = nil }
        return result
    }

    private func all() -> [String: Entry] {
        guard let data = defaults.data(forKey: Self.key) else { return [:] }
        return (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:]
    }
}
