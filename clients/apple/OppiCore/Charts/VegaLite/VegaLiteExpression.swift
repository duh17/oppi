import Foundation

/// The Vega expression subset a view may use in `filter`, `calculate`,
/// `labelExpr`, and condition `test`: `datum.f` and `datum['f']`, literals,
/// arithmetic, comparison, logic, `?:`, array literals with indexing, and the
/// functions in `VegaLiteSubset.expressionFunctions`. Anything else is outside the subset, so the
/// block falls back instead of drawing something different from the official
/// renderer.
indirect enum VegaLiteExpression: Equatable, Sendable {
    case literal(VegaLiteValue)
    /// `datum.name` / `datum['name']`.
    case field(String)
    case array([VegaLiteExpression])
    case index(VegaLiteExpression, VegaLiteExpression)
    case unary(String, VegaLiteExpression)
    case binary(String, VegaLiteExpression, VegaLiteExpression)
    case conditional(VegaLiteExpression, VegaLiteExpression, VegaLiteExpression)
    case call(String, [VegaLiteExpression])

    enum ParseError: Error, Equatable, Sendable {
        case syntax(String)
        case outside(String)

        var message: String {
            switch self {
            case .syntax(let text), .outside(let text): text
            }
        }
    }

    /// Parses `source`. Selection param names read as an empty selection in a
    /// static chart, so they are accepted and evaluate to null.
    static func parse(_ source: String, params: Set<String> = []) throws(ParseError) -> Self {
        var parser = Parser(tokens: try tokenize(source), params: params)
        let expression = try parser.expression()
        guard parser.atEnd else { throw .syntax("unexpected '\(parser.current.text)' in expression") }
        return expression
    }

    // MARK: Evaluation

    /// Evaluates against one row. `lookup` reads a datum field.
    func evaluate(_ lookup: (String) -> VegaLiteValue) -> VegaLiteValue {
        switch self {
        case .literal(let value): return value
        case .field(let name): return lookup(name)
        case .array(let items): return .array(items.map { $0.evaluate(lookup) })
        case .index(let base, let key):
            let container = base.evaluate(lookup)
            let keyValue = key.evaluate(lookup)
            switch container {
            case .array(let items):
                let n = keyValue.number
                guard n.isFinite, n >= 0, n == n.rounded(), Int(n) < items.count else { return .null }
                return items[Int(n)]
            case .string(let text):
                if case .string("length") = keyValue { return .number(Double(text.utf16.count)) }
                let n = keyValue.number
                let units = Array(text.utf16)
                guard n.isFinite, n >= 0, n == n.rounded(), Int(n) < units.count else { return .null }
                return .string(String(utf16CodeUnits: [units[Int(n)]], count: 1))
            default:
                return .null
            }
        case .unary(let op, let operand):
            let value = operand.evaluate(lookup)
            switch op {
            case "!": return .bool(!value.truthy)
            case "-": return .number(-value.number)
            default: return .number(value.number)
            }
        case .binary(let op, let lhs, let rhs):
            if op == "&&" {
                let left = lhs.evaluate(lookup)
                return left.truthy ? rhs.evaluate(lookup) : left
            }
            if op == "||" {
                let left = lhs.evaluate(lookup)
                return left.truthy ? left : rhs.evaluate(lookup)
            }
            let a = lhs.evaluate(lookup), b = rhs.evaluate(lookup)
            switch op {
            case "+": return VegaLiteValue.add(a, b)
            case "-": return .number(a.number - b.number)
            case "*": return .number(a.number * b.number)
            case "/": return .number(a.number / b.number)
            case "%":
                let x = a.number, y = b.number
                return .number(y == 0 ? .nan : x.truncatingRemainder(dividingBy: y))
            case "<": return .bool(VegaLiteValue.compare(a, b) == .orderedAscending)
            case ">": return .bool(VegaLiteValue.compare(a, b) == .orderedDescending)
            case "<=":
                let order = VegaLiteValue.compare(a, b)
                return .bool(order == .orderedAscending || order == .orderedSame)
            case ">=":
                let order = VegaLiteValue.compare(a, b)
                return .bool(order == .orderedDescending || order == .orderedSame)
            case "==": return .bool(VegaLiteValue.looseEquals(a, b))
            case "!=": return .bool(!VegaLiteValue.looseEquals(a, b))
            case "===": return .bool(VegaLiteValue.strictEquals(a, b))
            case "!==": return .bool(!VegaLiteValue.strictEquals(a, b))
            default: return .null
            }
        case .conditional(let test, let yes, let no):
            return test.evaluate(lookup).truthy ? yes.evaluate(lookup) : no.evaluate(lookup)
        case .call(let name, let arguments):
            return Self.call(name, arguments.map { $0.evaluate(lookup) })
        }
    }

    private static func call(_ name: String, _ args: [VegaLiteValue]) -> VegaLiteValue {
        func n(_ i: Int) -> Double { i < args.count ? args[i].number : .nan }
        func dateParts(_ component: Calendar.Component) -> VegaLiteValue {
            let ms = n(0)
            guard ms.isFinite else { return .number(.nan) }
            let calendar = VegaLiteTimeFormat.calendar(utc: false)
            let value = calendar.component(component, from: Date(timeIntervalSince1970: ms / 1000))
            switch component {
            case .month: return .number(Double(value - 1))
            case .weekday: return .number(Double(value - 1))
            default: return .number(Double(value))
            }
        }
        switch name {
        case "abs": return .number(abs(n(0)))
        case "ceil": return .number(ceil(n(0)))
        case "floor": return .number(floor(n(0)))
        case "round":
            // JavaScript rounds half toward +∞.
            return .number(floor(n(0) + 0.5))
        case "sqrt": return .number(sqrt(n(0)))
        case "pow": return .number(pow(n(0), n(1)))
        case "log": return .number(Foundation.log(n(0)))
        case "exp": return .number(Foundation.exp(n(0)))
        case "min": return .number(args.isEmpty ? .infinity : args.map(\.number).reduce(.infinity) { $0.isNaN || $1.isNaN ? .nan : Swift.min($0, $1) })
        case "max": return .number(args.isEmpty ? -.infinity : args.map(\.number).reduce(-.infinity) { $0.isNaN || $1.isNaN ? .nan : Swift.max($0, $1) })
        case "clamp": return .number(Swift.max(n(1), Swift.min(n(2), n(0))))
        case "isValid": return .bool(args.first?.isValid ?? false)
        case "toNumber":
            guard let value = args.first, value != .null, value != .string("") else { return .null }
            return .number(value.number)
        case "toString":
            guard let value = args.first, value != .null, value != .string("") else { return .null }
            return .string(value.string)
        case "format":
            guard args.count >= 2 else { return .null }
            return .string(VegaLiteNumberFormat.format(args[0].number, args[1].string))
        case "timeFormat", "utcFormat":
            guard args.count >= 2 else { return .null }
            return .string(VegaLiteTimeFormat.format(args[0].number, args[1].string, utc: name == "utcFormat"))
        case "year": return dateParts(.year)
        case "month": return dateParts(.month)
        case "date": return dateParts(.day)
        case "day": return dateParts(.weekday)
        case "hours": return dateParts(.hour)
        default: return .null
        }
    }

    /// Every datum field the expression reads.
    var fields: Set<String> {
        switch self {
        case .literal: []
        case .field(let name): [name]
        case .array(let items): items.reduce(into: []) { $0.formUnion($1.fields) }
        case .index(let a, let b), .binary(_, let a, let b): a.fields.union(b.fields)
        case .unary(_, let a): a.fields
        case .conditional(let a, let b, let c): a.fields.union(b.fields).union(c.fields)
        case .call(_, let args): args.reduce(into: []) { $0.formUnion($1.fields) }
        }
    }

    // MARK: Lexer

    struct Token: Equatable, Sendable {
        enum Kind: Equatable, Sendable { case number, string, identifier, punct, end }
        let kind: Kind
        let text: String
    }

    private static func tokenize(_ source: String) throws(ParseError) -> [Token] {
        let chars = Array(source)
        var tokens: [Token] = []
        var i = 0
        let punctuation = ["===", "!==", "==", "!=", "<=", ">=", "&&", "||", "<", ">", "+", "-", "*", "/", "%", "!", "?", ":", "(", ")", "[", "]", ",", "."]
        while i < chars.count {
            let c = chars[i]
            if c.isWhitespace { i += 1; continue }
            if c.isNumber || (c == "." && i + 1 < chars.count && chars[i + 1].isNumber) {
                var text = ""
                while i < chars.count, chars[i].isNumber || chars[i] == "." { text.append(chars[i]); i += 1 }
                if i < chars.count, chars[i] == "e" || chars[i] == "E" {
                    text.append(chars[i]); i += 1
                    if i < chars.count, chars[i] == "+" || chars[i] == "-" { text.append(chars[i]); i += 1 }
                    while i < chars.count, chars[i].isNumber { text.append(chars[i]); i += 1 }
                }
                tokens.append(Token(kind: .number, text: text))
                continue
            }
            if c == "'" || c == "\"" {
                var text = ""
                i += 1
                var closed = false
                while i < chars.count {
                    let d = chars[i]
                    if d == c { closed = true; i += 1; break }
                    if d == "\\", i + 1 < chars.count {
                        let e = chars[i + 1]
                        switch e {
                        case "n": text.append("\n")
                        case "t": text.append("\t")
                        default: text.append(e)
                        }
                        i += 2
                        continue
                    }
                    text.append(d)
                    i += 1
                }
                guard closed else { throw .syntax("unterminated string in expression") }
                tokens.append(Token(kind: .string, text: text))
                continue
            }
            if c.isLetter || c == "_" || c == "$" {
                var text = ""
                while i < chars.count, chars[i].isLetter || chars[i].isNumber || chars[i] == "_" || chars[i] == "$" {
                    text.append(chars[i]); i += 1
                }
                tokens.append(Token(kind: .identifier, text: text))
                continue
            }
            guard let op = punctuation.first(where: { op in
                let opChars = Array(op)
                return i + opChars.count <= chars.count && Array(chars[i..<i + opChars.count]) == opChars
            }) else {
                throw .syntax("unexpected character '\(c)' in expression")
            }
            tokens.append(Token(kind: .punct, text: op))
            i += op.count
        }
        tokens.append(Token(kind: .end, text: ""))
        return tokens
    }

    // MARK: Parser (precedence climbing)

    private struct Parser {
        let tokens: [Token]
        let params: Set<String>
        var position = 0
        var depth = 0

        init(tokens: [Token], params: Set<String>) {
            self.tokens = tokens
            self.params = params
        }

        var current: Token { tokens[position] }
        var atEnd: Bool { current.kind == .end }

        mutating func advance() -> Token {
            let token = tokens[position]
            if position < tokens.count - 1 { position += 1 }
            return token
        }

        mutating func expect(_ text: String) throws(ParseError) {
            guard current.kind == .punct, current.text == text else {
                throw .syntax("expected '\(text)' in expression")
            }
            _ = advance()
        }

        mutating func expression() throws(ParseError) -> VegaLiteExpression {
            depth += 1
            defer { depth -= 1 }
            guard depth < 200 else { throw .syntax("expression nests too deeply") }
            let test = try binary(0)
            guard current.kind == .punct, current.text == "?" else { return test }
            _ = advance()
            let yes = try expression()
            try expect(":")
            let no = try expression()
            return .conditional(test, yes, no)
        }

        static let precedence: [String: Int] = [
            "||": 1, "&&": 2,
            "==": 3, "!=": 3, "===": 3, "!==": 3,
            "<": 4, ">": 4, "<=": 4, ">=": 4,
            "+": 5, "-": 5,
            "*": 6, "/": 6, "%": 6,
        ]

        mutating func binary(_ minimum: Int) throws(ParseError) -> VegaLiteExpression {
            var lhs = try unary()
            while current.kind == .punct, let level = Self.precedence[current.text], level > minimum {
                let op = advance().text
                let rhs = try binary(level)
                lhs = .binary(op, lhs, rhs)
            }
            return lhs
        }

        mutating func unary() throws(ParseError) -> VegaLiteExpression {
            if current.kind == .punct, ["!", "-", "+"].contains(current.text) {
                let op = advance().text
                depth += 1
                defer { depth -= 1 }
                guard depth < 200 else { throw .syntax("expression nests too deeply") }
                return .unary(op, try unary())
            }
            return try postfix()
        }

        mutating func postfix() throws(ParseError) -> VegaLiteExpression {
            var base = try primary()
            while current.kind == .punct {
                if current.text == "[" {
                    _ = advance()
                    let key = try expression()
                    try expect("]")
                    base = Self.member(base, key)
                } else if current.text == "." {
                    _ = advance()
                    guard current.kind == .identifier else { throw .syntax("expected a name after '.'") }
                    base = Self.member(base, .literal(.string(advance().text)))
                } else {
                    break
                }
            }
            return base
        }

        /// `datum.x` reads a field; anything else indexes a value.
        static func member(_ base: VegaLiteExpression, _ key: VegaLiteExpression) -> VegaLiteExpression {
            if case .call("datum", []) = base, case .literal(.string(let name)) = key {
                return .field(name)
            }
            return .index(base, key)
        }

        mutating func primary() throws(ParseError) -> VegaLiteExpression {
            let token = advance()
            switch token.kind {
            case .number:
                guard let value = Double(token.text) else { throw .syntax("bad number '\(token.text)'") }
                return .literal(.number(value))
            case .string:
                return .literal(.string(token.text))
            case .identifier:
                if current.kind == .punct, current.text == "(" {
                    guard VegaLiteSubset.expressionFunctions.contains(token.text) else {
                        throw .outside("expression function \(token.text)() is outside the subset")
                    }
                    _ = advance()
                    var args: [VegaLiteExpression] = []
                    if !(current.kind == .punct && current.text == ")") {
                        repeat {
                            args.append(try expression())
                        } while current.kind == .punct && current.text == "," && advance().text == ","
                    }
                    try expect(")")
                    return .call(token.text, args)
                }
                switch token.text {
                case "datum":
                    // Marker that `member` turns into a field read.
                    return .call("datum", [])
                case "true": return .literal(.bool(true))
                case "false": return .literal(.bool(false))
                case "null": return .literal(.null)
                case "NaN": return .literal(.number(.nan))
                case "Infinity": return .literal(.number(.infinity))
                case "PI": return .literal(.number(.pi))
                case "E": return .literal(.number(M_E))
                default:
                    if params.contains(token.text) { return .literal(.null) }
                    throw .outside("expression name '\(token.text)' is outside the subset")
                }
            case .punct:
                if token.text == "(" {
                    let inner = try expression()
                    try expect(")")
                    return inner
                }
                if token.text == "[" {
                    var items: [VegaLiteExpression] = []
                    if !(current.kind == .punct && current.text == "]") {
                        repeat {
                            items.append(try expression())
                        } while current.kind == .punct && current.text == "," && advance().text == ","
                    }
                    try expect("]")
                    return .array(items)
                }
                throw .syntax("unexpected '\(token.text)' in expression")
            case .end:
                throw .syntax("expression ends early")
            }
        }
    }
}
