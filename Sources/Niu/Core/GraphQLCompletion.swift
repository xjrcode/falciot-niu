import Foundation

/// What a GraphQL editor offers while typing: the console of a GraphQL connection and its blocks in Global SQL. Pure:
/// the text, the cursor (UTF-16 offset) and the introspected schema in; suggestions and the range they replace out.
///
/// The document before the cursor is read as a stack of places (comments and strings skipped): a selection set of a
/// type (its fields, `__typename`; after `... on` the types it may be), a field's arguments (their names, then after
/// `:` the values the argument's type takes: enum values, `true`/`false`, `null`, the operation's `$variables`), an
/// input object (its fields, then their values), and an operation's variable definitions (after `:` the input types).
/// At the top: `query`, `mutation` (when allowed) and `fragment`.
enum GraphQLCompletion {
    typealias Schema = GraphQLAPI.Schema

    enum Frame: Equatable {
        /// A selection set of a type ("": not known).
        case selection(String)
        /// The arguments of a field of a type.
        case arguments(String, String)
        /// An input object's fields.
        case input(String)
        /// A list value: its items' type.
        case list(String)
        /// An operation's variable definitions.
        case variables
    }

    struct Context: Equatable {
        var frames: [Frame] = []
        var operation = "query"
        /// The last field named in the selection on top (after an alias, the field itself).
        var lastField: String?
        /// The argument or input field whose value comes next (after its `:`).
        var argument: String?
        var valuePosition = false
        var spread = false
        var onType = false
        var condition: String?
        var variables: [String] = []
    }

    static func isNameStart(_ c: UInt16) -> Bool { (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 }
    static func isName(_ c: UInt16) -> Bool { isNameStart(c) || (c >= 48 && c <= 57) }

    /// The places open at `end` (an offset of `u`). Pure: tested.
    static func context(_ u: [UInt16], to end: Int, schema s: Schema?) -> Context {
        var c = Context()
        var i = 0
        var fragmentOn = false
        func top() -> Frame? { c.frames.last }
        func fieldType(_ parent: String, _ name: String?) -> GraphQLAPI.TypeRef? {
            guard let name else { return nil }
            if name == "__typename" { return .named("String") }
            return s?.types[parent]?.field(name)?.type
        }
        func argumentType() -> GraphQLAPI.TypeRef? {
            switch top() {
            case .arguments(let t, let f)?: return c.argument.flatMap { a in s?.types[t]?.field(f)?.arg(a)?.type }
            case .input(let t)?: return c.argument.flatMap { a in s?.types[t]?.inputFields.first { $0.name == a }?.type }
            default: return nil
            }
        }
        func valueDone() {
            switch top() {
            case .arguments?, .input?: c.valuePosition = false; c.argument = nil
            default: break
            }
        }
        while i < end {
            let ch = u[i]
            if ch == 35 {                                                   // # comment
                while i < end && u[i] != 10 { i += 1 }
                continue
            }
            if ch == 34 {                                                   // "string" or """block"""
                let block = i + 2 < end && u[i + 1] == 34 && u[i + 2] == 34
                i += block ? 3 : 1
                while i < end {
                    if block, u[i] == 34, i + 2 < u.count, u[i + 1] == 34, u[i + 2] == 34 { i += 3; break }
                    if !block, u[i] == 92 { i += 2; continue }
                    if !block, u[i] == 34 { i += 1; break }
                    i += 1
                }
                valueDone()
                continue
            }
            if isNameStart(ch) || ch == 36 {                                // a name or a $variable
                var j = i + 1
                while j < end && isName(u[j]) { j += 1 }
                let w = String(decoding: u[i..<j], as: UTF16.self)
                i = j
                switch top() {
                case nil:
                    if ["query", "mutation", "subscription", "fragment"].contains(w) { c.operation = w }
                    else if c.operation == "fragment" && w == "on" { fragmentOn = true }
                    else if fragmentOn { c.condition = w; fragmentOn = false }
                case .variables?:
                    if w.hasPrefix("$"), w.count > 1 { c.variables.append(String(w.dropFirst())) }
                    c.valuePosition = false
                case .selection?:
                    if c.spread && w == "on" { c.onType = true; c.spread = false }
                    else if c.onType { c.condition = w; c.onType = false }
                    else if c.spread { c.spread = false }                   // a named fragment
                    else { c.lastField = w }
                case .arguments?, .input?:
                    if c.valuePosition { valueDone() } else { c.argument = w }
                case .list?:
                    break
                }
                continue
            }
            if (ch >= 48 && ch <= 57) || ch == 45 {                         // a number
                while i < end && (isName(u[i]) || u[i] == 46 || u[i] == 45 || u[i] == 43) { i += 1 }
                valueDone()
                continue
            }
            switch ch {
            case 123:                                                       // {
                switch top() {
                case nil:
                    let root = c.condition ?? (c.operation == "mutation" ? s?.mutationType : c.operation == "subscription" ? nil : s?.queryType)
                    c.frames.append(.selection(root ?? ""))
                    c.condition = nil
                case .selection(let t)?:
                    let type = c.condition ?? fieldType(t, c.lastField)?.base ?? ""
                    c.frames.append(.selection(type))
                    c.condition = nil
                    c.lastField = nil
                case .arguments?, .input?:
                    c.frames.append(.input(argumentType()?.base ?? ""))
                    c.valuePosition = false
                    c.argument = nil
                case .list(let t)?:
                    c.frames.append(.input(t))
                case .variables?:
                    break
                }
            case 125:                                                       // }
                if case .selection? = top() { c.frames.removeLast(); c.lastField = nil }
                else if case .input? = top() { c.frames.removeLast(); valueDone() }
            case 40:                                                        // (
                switch top() {
                case nil: c.frames.append(.variables)
                case .selection(let t)?: c.frames.append(.arguments(t, c.lastField ?? ""))
                default: break
                }
                c.valuePosition = false
                c.argument = nil
            case 41:                                                        // )
                while let f = top() {
                    c.frames.removeLast()
                    if case .arguments = f { break }
                    if case .variables = f { break }
                }
                c.valuePosition = false
                c.argument = nil
            case 58:                                                        // :
                switch top() {
                case .arguments?, .input?, .variables?: c.valuePosition = true
                default: break
                }
            case 91:                                                        // [
                if c.valuePosition, let t = argumentType() { c.frames.append(.list(t.base)) }
            case 93:                                                        // ]
                if case .list? = top() { c.frames.removeLast() }
                valueDone()
            case 44:                                                        // ,
                valueDone()
                if case .variables? = top() { c.valuePosition = false }
            case 46:                                                        // ...
                if i + 2 < end, u[i + 1] == 46, u[i + 2] == 46 { c.spread = true; i += 3; continue }
            case 64:                                                        // @directive: its name skipped
                var j = i + 1
                while j < end && isName(u[j]) { j += 1 }
                i = j
                continue
            default:
                break
            }
            i += 1
        }
        return c
    }

    static func suggest(text: String, cursor: Int, schema s: Schema?, mutations: Bool = true) -> SQLCompletion.Result? {
        let u = Array(text.utf16)
        guard cursor >= 0, cursor <= u.count else { return nil }
        var start = cursor
        while start > 0, isName(u[start - 1]) { start -= 1 }
        let dollar = start > 0 && u[start - 1] == 36
        if dollar { start -= 1 }
        let prefix = String(decoding: u[(dollar ? start + 1 : start)..<cursor], as: UTF16.self)
        if inCommentOrString(u, at: start) { return nil }
        let c = context(u, to: start, schema: s)
        typealias Item = SQLCompletion.Suggestion
        func result(_ items: [Item], open: Bool) -> SQLCompletion.Result? {
            let p = prefix.lowercased()
            func key(_ i: Item) -> String { (i.text.hasPrefix("$") ? String(i.text.dropFirst()) : i.text).lowercased() }
            let first = items.filter { p.isEmpty || key($0).hasPrefix(p) }
            let inside = items.filter { !p.isEmpty && !key($0).hasPrefix(p) && key($0).contains(p) }
            let ranked = first + inside
            guard !ranked.isEmpty else { return nil }
            var r = SQLCompletion.Result(range: NSRange(location: start, length: cursor - start), items: Array(ranked.prefix(SQLCompletion.maxItems)),
                                         prefix: dollar ? "$" + prefix : prefix, qualified: false)
            r.values = open
            return r
        }
        let vars: [Item] = c.variables.map { Item(text: "$" + $0, kind: .alias) }
        if dollar { return result(vars, open: true) }
        func values(_ t: GraphQLAPI.TypeRef?) -> [Item] {
            var out: [Item] = []
            if let t, let e = s?.types[t.base], e.kind == "ENUM" { out += e.enumValues.map { Item(text: $0, kind: .value, detail: e.name) } }
            if t?.base == "Boolean" { out += ["true", "false"].map { Item(text: $0, kind: .value) } }
            out += vars
            if t?.isNonNull != true { out.append(Item(text: "null", kind: .keyword)) }
            return out
        }
        func argType(_ frame: Frame) -> GraphQLAPI.TypeRef? {
            switch frame {
            case .arguments(let t, let f): return c.argument.flatMap { a in s?.types[t]?.field(f)?.arg(a)?.type }
            case .input(let t): return c.argument.flatMap { a in s?.types[t]?.inputFields.first { $0.name == a }?.type }
            default: return nil
            }
        }
        guard let top = c.frames.last else {
            let words = ["query", "fragment"] + (mutations && s?.mutationType != nil ? ["mutation"] : [])
            return result(words.map { Item(text: $0, kind: .keyword) }, open: false)
        }
        switch top {
        case .selection(let t):
            guard let s, let type = s.types[t] else { return nil }
            if c.onType {
                let options = type.kind == "INTERFACE"
                    ? s.types.values.filter { $0.kind == "OBJECT" && $0.interfaces.contains(t) }.map(\.name).sorted()
                    : [t]
                return result(options.map { Item(text: $0, kind: .table) }, open: true)
            }
            // A name already followed by its arguments or selection is only renamed.
            var after = cursor
            while after < u.count, u[after] == 32 || u[after] == 9 || u[after] == 10 || u[after] == 13 { after += 1 }
            let bare = after < u.count && (u[after] == 40 || u[after] == 123)
            var items = type.fields.filter { !$0.deprecated }.map { f in
                let (text, back) = bare ? (f.name, 0) : snippet(f, schema: s)
                return Item(text: text, kind: s.types[f.type.base]?.isComposite == true ? .table : .column, detail: f.type.text,
                            label: text == f.name ? "" : f.name, caretBack: back)
            }
            items.append(Item(text: "__typename", kind: .column, detail: "String!"))
            return result(items, open: false)
        case .arguments(let t, let f):
            if c.valuePosition { return result(values(argType(top)), open: true) }
            let args = s?.types[t]?.field(f)?.args ?? []
            return result(args.map { Item(text: $0.name + ": ", kind: .column, detail: $0.type.text, label: $0.name) }, open: true)
        case .input(let t):
            if c.valuePosition { return result(values(argType(top)), open: true) }
            let fields = s?.types[t]?.inputFields ?? []
            return result(fields.map { Item(text: $0.name + ": ", kind: .column, detail: $0.type.text, label: $0.name) }, open: true)
        case .list(let t):
            return result(values(.named(t)), open: true)
        case .variables:
            guard c.valuePosition, let s else { return nil }
            let types = s.types.values.filter { ["SCALAR", "ENUM", "INPUT_OBJECT"].contains($0.kind) && !$0.name.hasPrefix("__") }
                .map(\.name).sorted()
            return result(types.map { Item(text: $0, kind: .table) }, open: true)
        }
    }

    /// What choosing a field puts in, and how far before its end the cursor goes: its required arguments with the
    /// cursor at the first value (`order(id: |)`), an object's braces (`shop { | }`), and for a paged list its first
    /// rows and their fields (`orders(first: 10) { nodes { | } }`). A plain field is its name. Pure: tested.
    static func snippet(_ f: GraphQLAPI.Field, schema s: Schema) -> (String, Int) {
        let required = f.requiredArgs
        let caret = "\u{1}"
        var args = required.enumerated().map { i, a in a.name + ": " + (i == 0 ? caret : "") }
        var body = ""
        if let t = s.types[f.type.base], t.isComposite {
            let connection = t.field("pageInfo") != nil && (t.field("nodes") != nil || t.field("edges") != nil)
            if connection, required.isEmpty, f.arg("first") != nil { args = ["first: 10"] }
            // A selection is never left empty (a server refuses `{ }`): a couple of the row's scalar fields go in, the
            // cursor after them for more.
            let nodeType = connection ? (s.types[t.field("nodes")?.type.base ?? ""] ?? s.types[s.types[t.field("edges")?.type.base ?? ""]?.field("node")?.type.base ?? ""]) : t
            let leaves = nodeType.map { GraphQLAPI.leafFields($0, s, max: 2).joined(separator: " ") } ?? ""
            let inner = (leaves.isEmpty ? "" : leaves + " ") + (required.isEmpty ? caret : "")
            body = " { " + (connection ? (t.field("nodes") != nil ? "nodes { " + inner + " }" : "edges { node { " + inner + " } }") : inner) + " }"
            body = body.replacingOccurrences(of: "  }", with: " }")
        }
        let text = f.name + (args.isEmpty ? "" : "(" + args.joined(separator: ", ") + ")") + body
        guard let r = text.range(of: caret) else { return (text, 0) }
        let back = text[r.upperBound...].utf16.count
        return (text.replacingCharacters(in: r, with: ""), back)
    }

    /// Whether `at` is inside a `#` comment or a string.
    static func inCommentOrString(_ u: [UInt16], at: Int) -> Bool {
        var i = 0
        while i < at {
            if u[i] == 35 {
                while i < u.count && u[i] != 10 { if i >= at { return true }; i += 1 }
                if i >= at { return true }
                continue
            }
            if u[i] == 34 {
                i += 1
                while i < u.count && u[i] != 34 { if u[i] == 92 { i += 1 }; i += 1 }
                if i >= at { return true }
            }
            i += 1
        }
        return false
    }

    // MARK: a block's columns

    struct Node: Equatable {
        var key: String
        var name: String
        var children: [Node] = []
    }

    /// How deep `tree` reads a selection.
    static let maxDepth = 64

    /// The selection of a document's first operation as a tree (aliases as keys, arguments and directives left out,
    /// inline fragments merged into their parent, named spreads dropped). Pure: tested.
    static func tree(_ doc: String) -> [Node] {
        var tokens: [String] = []
        let u = Array(doc.utf16)
        var i = 0
        while i < u.count {
            let ch = u[i]
            if ch == 35 { while i < u.count && u[i] != 10 { i += 1 }; continue }
            if ch == 34 {
                i += 1
                while i < u.count && u[i] != 34 { if u[i] == 92 { i += 1 }; i += 1 }
                i += 1
                tokens.append("\"")
                continue
            }
            if isNameStart(ch) || ch == 36 || ch == 64 {
                var j = i + 1
                while j < u.count && isName(u[j]) { j += 1 }
                tokens.append(String(decoding: u[i..<j], as: UTF16.self))
                i = j
                continue
            }
            if ch == 46, i + 2 < u.count, u[i + 1] == 46, u[i + 2] == 46 { tokens.append("..."); i += 3; continue }
            if [123, 125, 40, 41, 58].contains(ch) { tokens.append(String(UnicodeScalar(UInt8(ch)))) }
            i += 1
        }
        var p = 0
        func skipParens() {
            guard p < tokens.count, tokens[p] == "(" else { return }
            var depth = 0
            repeat {
                if tokens[p] == "(" { depth += 1 } else if tokens[p] == ")" { depth -= 1 }
                p += 1
            } while p < tokens.count && depth > 0
        }
        func skipDirectives() {
            while p < tokens.count, tokens[p].hasPrefix("@") { p += 1; skipParens() }
        }
        /// Past `maxDepth` levels a selection is skipped whole, not read: no real query nests that deep, and reading it
        /// would recurse once a level (a pasted document of thousands of `{` would overflow the stack).
        func skipSelection() {
            var depth = 0
            repeat {
                if tokens[p] == "{" { depth += 1 } else if tokens[p] == "}" { depth -= 1 }
                p += 1
            } while p < tokens.count && depth > 0
        }
        func selection(_ level: Int = 0) -> [Node] {
            var out: [Node] = []
            guard p < tokens.count, tokens[p] == "{" else { return out }
            if level >= maxDepth { skipSelection(); return out }
            p += 1
            while p < tokens.count, tokens[p] != "}" {
                let t = tokens[p]
                if t == "..." {
                    p += 1
                    if p < tokens.count, tokens[p] == "on" { p += 2 }
                    else if p < tokens.count, tokens[p] != "{", !tokens[p].hasPrefix("@") { p += 1; skipDirectives(); continue }
                    skipDirectives()
                    out += selection(level + 1)
                    continue
                }
                guard let f = t.utf16.first, isNameStart(f) else { p += 1; continue }
                var name = t
                p += 1
                if p + 1 < tokens.count, tokens[p] == ":" { name = tokens[p + 1]; p += 2 }
                skipParens()
                skipDirectives()
                out.append(Node(key: t, name: name, children: selection(level + 1)))
            }
            p += 1
            return out
        }
        while p < tokens.count {
            if tokens[p] == "{" { return selection() }
            if tokens[p] == "fragment" {
                while p < tokens.count, tokens[p] != "{" { p += 1 }
                _ = selection()
                continue
            }
            if tokens[p] == "(" { skipParens(); continue }
            p += 1
        }
        return []
    }

    /// The columns a GraphQL block gives (`GraphQLAPI.block`): the fields of the first list of objects its answer
    /// holds (a connection's `nodes` or `edges { node }`, or a field the schema says is a list of objects), an
    /// object one level deep as `field.sub`, sorted as the answer's keys are. Pure: tested.
    static func columns(_ doc: String, schema s: Schema?) -> [String] {
        func rows(_ nodes: [Node], parent: String?) -> ([Node], String?)? {
            let type = { (n: Node) in parent.flatMap { s?.types[$0]?.field(n.name)?.type } }
            if let n = nodes.first(where: { $0.name == "nodes" && !$0.children.isEmpty }) { return (n.children, type(n)?.base) }
            if let e = nodes.first(where: { $0.name == "edges" }), let n = e.children.first(where: { $0.name == "node" }), !n.children.isEmpty {
                return (n.children, type(e).flatMap { s?.types[$0.base]?.field("node")?.type.base })
            }
            for n in nodes.sorted(by: { $0.key < $1.key }) where !n.children.isEmpty {
                let t = type(n)
                if let t, t.isList, s?.types[t.base]?.isComposite == true { return (n.children, t.base) }
                if let r = rows(n.children, parent: t?.base) { return r }
            }
            return nil
        }
        let top = tree(doc)
        // Without the schema a plain list is not known as one: the first root field with a selection is the rows.
        guard let (found, rowType) = rows(top, parent: s?.queryType)
                ?? top.sorted(by: { $0.key < $1.key }).first(where: { !$0.children.isEmpty }).map({ ($0.children, nil) }) else { return [] }
        var out: [String] = []
        for n in found {
            let list = rowType.flatMap { s?.types[$0]?.field(n.name)?.type.isList } ?? false
            let flat = !list && !n.children.isEmpty && !n.children.contains { $0.name == "nodes" || $0.name == "edges" }
            if flat { out += n.children.map { n.key + "." + $0.key } } else { out.append(n.key) }
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0).inserted }.sorted()
    }
}
