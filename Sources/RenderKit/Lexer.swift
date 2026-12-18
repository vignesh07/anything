import Foundation

/// Token classes sent to the app as colour spans. Raw values are the wire format.
public enum Tok: UInt16 {
    case comment = 1, string, number, keyword, type, function, key, tag
}

struct Language {
    enum Mode { case code, markup, markdown }

    var keywords: Set<String> = []
    var literals: Set<String> = []
    var lineComments: [[UInt8]] = []
    var blockOpen: [UInt8] = []
    var blockClose: [UInt8] = []
    var quotes: [UInt8] = [0x22, 0x27]
    /// Delimiters of strings that may span rows, e.g. `"""` or a backtick.
    var multiline: [[UInt8]] = []
    var caseInsensitive = false
    var capitalTypes = true
    var calls = true
    /// A word or string followed by ':' is a key (JSON, YAML, CSS).
    var keyColon = false
    var mode = Mode.code

    /// Whether a row's colours can depend on earlier rows.
    var stateful: Bool { mode != .code || !blockOpen.isEmpty || !multiline.isEmpty }
}

/// A small, allocation-light lexer. It is deliberately forgiving: it never
/// fails, and the only thing it carries between rows is one byte of state
/// (inside a block comment, a multi-line string, a tag, or a code fence).
enum Lexer {
    static func lex<C: RandomAccessCollection>(
        _ s: C, _ lang: Language, lineStart: Bool, state: inout UInt8, emit: ((Int, Int, Tok) -> Void)?
    ) where C.Element: BinaryInteger, C.Index == Int {
        let n = s.count
        @inline(__always) func ch(_ i: Int) -> UInt32 { UInt32(truncatingIfNeeded: s[i]) }
        func starts(_ p: [UInt8], _ i: Int) -> Bool {
            guard !p.isEmpty, i + p.count <= n else { return false }
            for k in 0..<p.count where ch(i + k) != UInt32(p[k]) { return false }
            return true
        }
        func find(_ p: [UInt8], from: Int, escapes: Bool) -> Int? {
            var i = from
            while i + p.count <= n {
                if escapes && ch(i) == 0x5C {
                    i += 2
                    continue
                }
                if starts(p, i) { return i }
                i += 1
            }
            return nil
        }
        func isAlpha(_ c: UInt32) -> Bool {
            (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F || c == 0x24 || c >= 0x80
        }
        func isDigit(_ c: UInt32) -> Bool { c >= 0x30 && c <= 0x39 }
        func skipSpaces(_ i: Int) -> Int {
            var j = i
            while j < n, ch(j) == 0x20 || ch(j) == 0x09 { j += 1 }
            return j
        }

        switch lang.mode {
        case .markdown:
            let first = skipSpaces(0)
            if lineStart, starts(Array("```".utf8), first) || starts(Array("~~~".utf8), first) {
                emit?(0, n, .string)
                state = state == 1 ? 0 : 1
                return
            }
            if state == 1 { emit?(0, n, .string); return }
            guard let emit, first < n else { return }
            if lineStart, ch(first) == 0x23 { return emit(0, n, .keyword) }
            if lineStart, ch(first) == 0x3E { return emit(0, n, .comment) }
            var i = first
            while i < n {
                if ch(i) == 0x60, let end = find([0x60], from: i + 1, escapes: false) {
                    emit(i, end + 1 - i, .string)
                    i = end + 1
                } else if ch(i) == 0x5B, let close = find([0x5D, 0x28], from: i + 1, escapes: false),
                          let end = find([0x29], from: close + 2, escapes: false) {
                    emit(i, close + 1 - i, .key)
                    emit(close + 1, end - close, .comment)
                    i = end + 1
                } else {
                    i += 1
                }
            }

        case .markup:
            // state: 0 text, 1 inside <!-- -->, 2 inside a tag
            let commentEnd = Array("-->".utf8)
            var i = 0
            while i < n {
                if state == 1 {
                    if let end = find(commentEnd, from: i, escapes: false) {
                        emit?(i, end + 3 - i, .comment)
                        i = end + 3
                        state = 0
                    } else {
                        emit?(i, n - i, .comment)
                        return
                    }
                    continue
                }
                let c = ch(i)
                if state == 2 {
                    if c == 0x3E {
                        state = 0
                        i += 1
                    } else if c == 0x22 || c == 0x27 {
                        let end = find([UInt8(c)], from: i + 1, escapes: false).map { $0 + 1 } ?? n
                        emit?(i, end - i, .string)
                        i = end
                    } else if isAlpha(c) {
                        var j = i + 1
                        while j < n, isAlpha(ch(j)) || isDigit(ch(j)) || ch(j) == 0x2D || ch(j) == 0x3A { j += 1 }
                        emit?(i, j - i, .key)
                        i = j
                    } else {
                        i += 1
                    }
                    continue
                }
                if c == 0x3C {
                    if starts(Array("<!--".utf8), i) {
                        state = 1
                        continue
                    }
                    var j = i + 1
                    if j < n, ch(j) == 0x2F || ch(j) == 0x21 || ch(j) == 0x3F { j += 1 }
                    let nameStart = j
                    while j < n, isAlpha(ch(j)) || isDigit(ch(j)) || ch(j) == 0x2D || ch(j) == 0x3A { j += 1 }
                    if j > nameStart {
                        emit?(i, j - i, .tag)
                        state = 2
                    }
                    i = max(j, i + 1)
                } else if c == 0x26, let end = find([0x3B], from: i + 1, escapes: false), end - i <= 10 {
                    emit?(i, end + 1 - i, .number)
                    i = end + 1
                } else {
                    i += 1
                }
            }

        case .code:
            var i = 0
            while i < n {
                if state == 1 {
                    if let end = find(lang.blockClose, from: i, escapes: false) {
                        emit?(i, end + lang.blockClose.count - i, .comment)
                        i = end + lang.blockClose.count
                        state = 0
                    } else {
                        emit?(i, n - i, .comment)
                        return
                    }
                    continue
                }
                if state >= 2 {
                    let d = lang.multiline[min(Int(state) - 2, lang.multiline.count - 1)]
                    if let end = find(d, from: i, escapes: true) {
                        emit?(i, end + d.count - i, .string)
                        i = end + d.count
                        state = 0
                    } else {
                        emit?(i, n - i, .string)
                        return
                    }
                    continue
                }
                let c = ch(i)
                if c == 0x20 || c == 0x09 {
                    i += 1
                    continue
                }
                if lang.lineComments.contains(where: { starts($0, i) }) {
                    emit?(i, n - i, .comment)
                    return
                }
                if starts(lang.blockOpen, i) {
                    state = 1
                    let open = i
                    if let end = find(lang.blockClose, from: i + lang.blockOpen.count, escapes: false) {
                        emit?(open, end + lang.blockClose.count - open, .comment)
                        i = end + lang.blockClose.count
                        state = 0
                    } else {
                        emit?(open, n - open, .comment)
                        return
                    }
                    continue
                }
                if let m = lang.multiline.firstIndex(where: { starts($0, i) }) {
                    let d = lang.multiline[m]
                    if let end = find(d, from: i + d.count, escapes: true) {
                        emit?(i, end + d.count - i, .string)
                        i = end + d.count
                    } else {
                        emit?(i, n - i, .string)
                        state = UInt8(2 + m)
                        return
                    }
                    continue
                }
                if c < 0x80, lang.quotes.contains(UInt8(c)) {
                    let end = find([UInt8(c)], from: i + 1, escapes: true).map { $0 + 1 } ?? n
                    if let emit {
                        let after = skipSpaces(end)
                        let isKey = lang.keyColon && after < n && ch(after) == 0x3A
                        emit(i, end - i, isKey ? .key : .string)
                    }
                    i = end
                    continue
                }
                if isDigit(c) {
                    var j = i + 1
                    while j < n, isDigit(ch(j)) || isAlpha(ch(j)) || ch(j) == 0x2E { j += 1 }
                    emit?(i, j - i, .number)
                    i = j
                    continue
                }
                if isAlpha(c) {
                    var j = i + 1
                    while j < n, isAlpha(ch(j)) || isDigit(ch(j)) || (lang.keyColon && ch(j) == 0x2D) { j += 1 }
                    if let emit {
                        var word = ""
                        if j - i <= 24 {
                            var bytes: [UInt8] = []
                            for k in i..<j where ch(k) < 0x80 { bytes.append(UInt8(ch(k))) }
                            if bytes.count == j - i { word = String(decoding: bytes, as: UTF8.self) }
                        }
                        let lookup = lang.caseInsensitive ? word.lowercased() : word
                        let after = skipSpaces(j)
                        if lang.keywords.contains(lookup) {
                            emit(i, j - i, .keyword)
                        } else if lang.literals.contains(lookup) {
                            emit(i, j - i, .number)
                        } else if lang.keyColon, after < n, ch(after) == 0x3A, after + 1 == n || ch(after + 1) != 0x3A {
                            emit(i, j - i, .key)
                        } else if lang.calls, j < n, ch(j) == 0x28 {
                            emit(i, j - i, .function)
                        } else if lang.capitalTypes, c >= 0x41, c <= 0x5A, j - i > 1 {
                            emit(i, j - i, .type)
                        }
                    }
                    i = j
                    continue
                }
                i += 1
            }
        }
    }
}

enum Languages {
    private static func words(_ s: String) -> Set<String> { Set(s.split(separator: " ").map(String.init)) }
    private static func b(_ s: String) -> [UInt8] { Array(s.utf8) }

    private static func cLike(_ keywords: String, _ literals: String = "true false null", multiline: [String] = [],
                              quotes: String = "\"'") -> Language {
        Language(keywords: words(keywords), literals: words(literals), lineComments: [b("//")],
                 blockOpen: b("/*"), blockClose: b("*/"), quotes: b(quotes), multiline: multiline.map(b))
    }

    private static func hash(_ keywords: String, _ literals: String = "true false nil", multiline: [String] = [],
                             keyColon: Bool = false) -> Language {
        Language(keywords: words(keywords), literals: words(literals), lineComments: [b("#")],
                 multiline: multiline.map(b), keyColon: keyColon)
    }

    private static let swift = cLike(
        "actor any as associatedtype async await break case catch class continue default defer deinit do else enum extension fallthrough fileprivate final for func guard if import in indirect init inout internal is lazy let mutating nonisolated open operator override private protocol public repeat required rethrows return self Self some static struct subscript super switch throw throws try typealias unowned var weak where while",
        "true false nil", multiline: ["\"\"\""], quotes: "\"")
    private static let javascript = cLike(
        "abstract as async await break case catch class const continue debugger declare default delete do else enum export extends finally for from function get if implements import in instanceof interface is keyof let namespace new of private protected public readonly return set static super switch this throw try type typeof var void while with yield echo foreach",
        "true false null undefined NaN Infinity", multiline: ["`"])
    private static let c = cLike(
        "auto break case catch char class const constexpr continue default delete do double else enum explicit extern float for friend goto if inline int long namespace new noexcept operator private protected public register return short signed sizeof static struct switch template this throw try typedef typename union unsigned using virtual void volatile while bool override final include define ifdef ifndef endif pragma import interface implementation end property",
        "true false NULL nullptr nil YES NO")
    private static let java = cLike(
        "abstract as assert async await base boolean break byte case catch char class companion const continue data def default do double dynamic else enum extends final finally float for fun get if implements import in instanceof int interface internal is lateinit long match namespace native new object open operator out override package private protected public readonly record return sealed set short static string struct super suspend switch synchronized this throw throws trait try typeof using val var virtual void volatile when where while with yield",
        multiline: ["\"\"\""])
    private static let go = cLike(
        "break case chan const continue default defer else fallthrough for func go goto if import interface map package range return select struct switch type var",
        "true false nil iota", multiline: ["`"])
    private static let rust = cLike(
        "as async await break const continue crate dyn else enum extern fn for if impl in let loop match mod move mut pub ref return self Self static struct super trait type unsafe use where while comptime defer errdefer orelse test try",
        "true false null undefined", quotes: "\"")
    private static let python = hash(
        "and as assert async await break case class continue def del elif else except finally for from global if import in is lambda match nonlocal not or pass raise return try while with yield",
        "True False None self", multiline: ["\"\"\"", "'''"])
    private static let ruby = hash(
        "alias and begin break case class def defined do else elsif end ensure for if in module next not or redo require rescue retry return self super then undef unless until when while yield defmodule defp fn use my sub local our package function")
    private static let shell = hash(
        "if then else elif fi for while until do done case esac function in select return exit export local readonly declare echo source alias unset set", "")
    private static let yaml = hash("", "true false null yes no on off", keyColon: true)
    private static let json: Language = {
        var l = cLike("", "true false null", quotes: "\"")
        l.keyColon = true
        l.calls = false
        l.capitalTypes = false
        return l
    }()
    private static let css = Language(
        literals: words("inherit initial unset none auto important"), blockOpen: b("/*"), blockClose: b("*/"),
        capitalTypes: false, keyColon: true)
    private static let sql = Language(
        keywords: words("select from where insert into values update set delete create table alter drop index view join inner left right outer full on as and or not is in like between group by order having limit offset union all distinct primary key foreign references default constraint begin commit rollback case when then else end exists with returning if"),
        literals: words("null true false"), lineComments: [b("--")], blockOpen: b("/*"), blockClose: b("*/"),
        caseInsensitive: true, capitalTypes: false)
    private static let lua = Language(
        keywords: words("and break do else elseif end for function goto if in local not or repeat return then until while"),
        literals: words("true false nil"), lineComments: [b("--")], capitalTypes: false)
    private static let haskell = Language(
        keywords: words("case class data deriving do else if import in infix infixl infixr instance let module newtype of then type where"),
        lineComments: [b("--")], blockOpen: b("{-"), blockClose: b("-}"), quotes: b("\""))
    private static let markup = Language(mode: .markup)
    private static let markdown = Language(mode: .markdown)

    private static let byExtension: [String: Language] = {
        var map: [String: Language] = [:]
        func add(_ exts: String, _ lang: Language) { exts.split(separator: " ").forEach { map[String($0)] = lang } }
        add("swift", swift)
        add("js jsx ts tsx mjs cjs php vue svelte", javascript)
        add("c h cpp cc cxx hpp hh m mm glsl metal", c)
        add("java kt kts scala cs dart groovy gradle", java)
        add("go", go)
        add("rs zig", rust)
        add("py pyw pyi", python)
        add("rb pl pm r ex exs", ruby)
        add("sh bash zsh fish", shell)
        add("yaml yml toml ini conf cfg env", yaml)
        add("json jsonl ndjson jsonc geojson", json)
        add("css scss less", css)
        add("sql", sql)
        add("lua", lua)
        add("hs", haskell)
        add("html htm xml svg plist xhtml xsl rss", markup)
        add("md markdown", markdown)
        return map
    }()

    private static let byName: [String: Language] = [
        "makefile": shell, "dockerfile": shell, "gemfile": ruby, "rakefile": ruby, "podfile": ruby,
        ".zshrc": shell, ".bashrc": shell, ".gitignore": shell, "package.swift": swift,
    ]

    static func named(_ fileName: String) -> Language? {
        let lower = fileName.lowercased()
        return byName[lower] ?? byExtension[(lower as NSString).pathExtension]
    }
}
