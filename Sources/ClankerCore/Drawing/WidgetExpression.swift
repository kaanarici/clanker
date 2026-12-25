import Foundation

/// Evaluates simple arithmetic expressions (`+ - * / ^ ( )`, variables, and `pow/sqrt/min/max/round/abs/sin/cos`)
/// so native SwiftUI sliders drive metrics and Swift Charts live at 120 Hz without a WebView.
public enum WidgetExpression {
    private enum Token {
        case number(Double), ident(String), op(Character), lparen, rparen, comma
    }

    /// Near the largest number there is, a chart can't work out its axis.
    static let largest = 1e100

    public static func evaluate(_ input: String, env: [String: Double]) -> Double? {
        let tokens = tokenize(input)
        // Every bracket goes a few calls deeper, and the stack ends before a long run of them does.
        guard (1...500).contains(tokens.count) else { return nil }
        var parser = Parser(tokens: tokens, env: env)
        guard let value = parser.parseExpression(), parser.index == tokens.count else { return nil }
        return value.within(largest)
    }

    /// Formats a computed number using compact descriptors (`currency`, `percent`, `integer`, `decimal`, or prefix/suffix like `"$%.0f"`).
    public static func format(_ value: Double, style: String?) -> String {
        switch style?.lowercased() {
        case "currency", "$":
            let f = NumberFormatter()
            f.numberStyle = .currency
            f.currencyCode = "USD"
            f.maximumFractionDigits = abs(value) >= 100 ? 0 : 2
            return f.string(from: NSNumber(value: value)) ?? String(format: "$%.0f", value)
        case "currency_delta":
            let sign = value >= 0 ? "+" : "-"
            let absV = abs(value)
            if absV >= 1_000_000 { return String(format: "%@$%.1fM", sign, absV / 1_000_000) }
            if absV >= 1_000 { return String(format: "%@$%.0fk", sign, absV / 1_000) }
            return String(format: "%@$%.0f", sign, absV)
        case "percent", "%":
            return String(format: "%.1f%%", value)
        case "integer", "int":
            let f = NumberFormatter()
            f.numberStyle = .decimal
            f.maximumFractionDigits = 0
            return f.string(from: NSNumber(value: value.rounded())) ?? String(format: "%.0f", value)
        case "decimal":
            return String(format: "%.2f", value)
        case let custom? where custom.contains("{v}"):
            let num = abs(value.rounded() - value) < 0.005 ? String(format: "%.0f", value) : String(format: "%.1f", value)
            return custom.replacingOccurrences(of: "{v}", with: num)
        default:
            if abs(value.rounded() - value) < 0.005 { return String(format: "%.0f", value) }
            return String(format: "%.1f", value)
        }
    }

    private static func tokenize(_ s: String) -> [Token] {
        var out: [Token] = []
        let chars = Array(s)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c.isWhitespace { i += 1; continue }
            if c.isNumber || (c == "." && i + 1 < chars.count && chars[i + 1].isNumber) {
                var j = i
                var seenDot = false
                while j < chars.count && (chars[j].isNumber || (chars[j] == "." && !seenDot)) {
                    if chars[j] == "." { seenDot = true }
                    j += 1
                }
                if let n = Double(String(chars[i..<j])) { out.append(.number(n)) }
                i = j
            } else if c.isLetter || c == "_" {
                var j = i
                while j < chars.count && (chars[j].isLetter || chars[j].isNumber || chars[j] == "_") { j += 1 }
                out.append(.ident(String(chars[i..<j])))
                i = j
            } else if "+-*/^".contains(c) {
                out.append(.op(c)); i += 1
            } else if c == "(" {
                out.append(.lparen); i += 1
            } else if c == ")" {
                out.append(.rparen); i += 1
            } else if c == "," {
                out.append(.comma); i += 1
            } else {
                return []
            }
        }
        return out
    }

    private struct Parser {
        let tokens: [Token]
        let env: [String: Double]
        var index = 0

        mutating func parseExpression() -> Double? {
            guard var lhs = parseTerm() else { return nil }
            while index < tokens.count {
                if case .op(let op) = tokens[index], op == "+" || op == "-" {
                    index += 1
                    guard let rhs = parseTerm() else { return nil }
                    lhs = op == "+" ? lhs + rhs : lhs - rhs
                } else { break }
            }
            return lhs
        }

        mutating func parseTerm() -> Double? {
            guard var lhs = parsePower() else { return nil }
            while index < tokens.count {
                if case .op(let op) = tokens[index], op == "*" || op == "/" {
                    index += 1
                    guard let rhs = parsePower() else { return nil }
                    lhs = op == "*" ? lhs * rhs : (rhs == 0 ? 0 : lhs / rhs)
                } else { break }
            }
            return lhs
        }

        mutating func parsePower() -> Double? {
            guard var base = parseUnary() else { return nil }
            if index < tokens.count, case .op("^") = tokens[index] {
                index += 1
                guard let exp = parsePower() else { return nil }
                base = Foundation.pow(base, exp)
            }
            return base
        }

        mutating func parseUnary() -> Double? {
            if index < tokens.count, case .op(let op) = tokens[index], op == "-" || op == "+" {
                index += 1
                guard let v = parseUnary() else { return nil }
                return op == "-" ? -v : v
            }
            return parsePrimary()
        }

        mutating func parsePrimary() -> Double? {
            guard index < tokens.count else { return nil }
            switch tokens[index] {
            case .number(let n):
                index += 1
                return n
            case .ident(let name):
                index += 1
                if index < tokens.count, case .lparen = tokens[index] {
                    index += 1
                    var args: [Double] = []
                    if index < tokens.count, case .rparen = tokens[index] {
                        index += 1
                    } else {
                        while true {
                            guard let arg = parseExpression() else { return nil }
                            args.append(arg)
                            if index < tokens.count, case .comma = tokens[index] { index += 1; continue }
                            guard index < tokens.count, case .rparen = tokens[index] else { return nil }
                            index += 1
                            break
                        }
                    }
                    return callFunc(name.lowercased(), args: args)
                }
                return env[name] ?? env[name.lowercased()]
            case .lparen:
                index += 1
                guard let v = parseExpression(), index < tokens.count, case .rparen = tokens[index] else { return nil }
                index += 1
                return v
            default:
                return nil
            }
        }

        private func callFunc(_ name: String, args: [Double]) -> Double? {
            switch (name, args.count) {
            case ("pow", 2): return Foundation.pow(args[0], args[1])
            case ("min", 2): return Swift.min(args[0], args[1])
            case ("max", 2): return Swift.max(args[0], args[1])
            case ("sqrt", 1): return args[0] >= 0 ? Foundation.sqrt(args[0]) : 0
            case ("abs", 1): return Swift.abs(args[0])
            case ("round", 1): return args[0].rounded()
            case ("floor", 1): return Foundation.floor(args[0])
            case ("ceil", 1): return Foundation.ceil(args[0])
            case ("sin", 1): return Foundation.sin(args[0])
            case ("cos", 1): return Foundation.cos(args[0])
            default: return nil
            }
        }
    }
}
