import Foundation

/// Scalar-level, POSIX-IFS-accurate shell syntax splitter (`;`, `|`, `&&`, `||`, `&`, `\n`, `$(...)`, `` `...` ``).
/// Operates exclusively on `Unicode.Scalar`s and ASCII IFS blanks (`0x20`, `0x09`) so combining marks (`>\u{0301}`),
/// non-breaking spaces (`\u{00A0}`), and incomplete operators (`ls |`, `| ls`) never bypass structural checks.
extension AirTTYCopilotGuards {
    struct ShellSyntaxAnalysis {
        let topLevelSegments: [String]
        let allSegments: [String]
        let hasComplexSyntax: Bool
    }

    static func trimASCIIBlanks(_ view: String.UnicodeScalarView) -> String {
        var arr = Array(view)
        while let f = arr.first, f == " " || f == "\t" { arr.removeFirst() }
        while arr.count >= 1, let l = arr.last, l == " " || l == "\t" {
            var bs = 0, i = arr.count - 1
            while i > 0 && arr[i - 1] == "\\" { bs += 1; i -= 1 }
            if bs % 2 == 1 { break }
            arr.removeLast()
        }
        var out = String.UnicodeScalarView()
        out.append(contentsOf: arr)
        return String(out)
    }

    static func trimASCIIBlanksAndNewlines(_ text: String) -> String {
        var arr = Array(text.unicodeScalars)
        while let f = arr.first, f == " " || f == "\t" || f == "\n" || f == "\r" { arr.removeFirst() }
        while let l = arr.last, l == " " || l == "\t" || l == "\n" || l == "\r" { arr.removeLast() }
        var out = String.UnicodeScalarView()
        out.append(contentsOf: arr)
        return String(out)
    }

    static func analyzeShellSyntax(_ input: String) -> ShellSyntaxAnalysis {
        let scalars = Array(input.unicodeScalars)
        var topSegments: [String] = []
        var nestedExpressions: [String] = []
        var hasComplex = false
        var expectingRightOperand = false
        var buf = String.UnicodeScalarView()
        var quote: Unicode.Scalar?
        var idx = 0

        func flushSegment(requiresLeftOperand: Bool, requiresRightOperand: Bool) {
            let seg = trimASCIIBlanks(buf)
            buf.removeAll(keepingCapacity: true)
            if seg.isEmpty {
                if requiresLeftOperand || expectingRightOperand {
                    hasComplex = true
                }
            } else {
                topSegments.append(seg)
            }
            expectingRightOperand = requiresRightOperand
        }

        while idx < scalars.count {
            let sc = scalars[idx]
            if sc.value < 0x20 && sc != "\n" && sc != "\t" { hasComplex = true }
            if quote == "'" {
                buf.append(sc)
                if sc == "'" { quote = nil }
                idx += 1; continue
            }
            if sc == "\\" {
                guard idx + 1 < scalars.count else {
                    return ShellSyntaxAnalysis(topLevelSegments: [], allSegments: [input], hasComplexSyntax: true)
                }
                buf.append(sc); buf.append(scalars[idx + 1])
                idx += 2; continue
            }
            if sc == "$" {
                hasComplex = true
                if idx + 1 < scalars.count, scalars[idx + 1] == "(" {
                    if let (inner, afterClose) = extractBalancedParens(in: scalars, openParenAt: idx + 1) {
                        nestedExpressions.append(inner)
                        buf.append(contentsOf: "$(\(inner))".unicodeScalars)
                        idx = afterClose; continue
                    }
                }
                buf.append(sc); idx += 1; continue
            }
            if sc == "`" {
                hasComplex = true
                var endIdx = idx + 1
                while endIdx < scalars.count && scalars[endIdx] != "`" { endIdx += 1 }
                guard endIdx < scalars.count else {
                    return ShellSyntaxAnalysis(topLevelSegments: [], allSegments: [input], hasComplexSyntax: true)
                }
                var innerView = String.UnicodeScalarView()
                innerView.append(contentsOf: scalars[(idx + 1)..<endIdx])
                let inner = String(innerView)
                nestedExpressions.append(inner)
                buf.append("`"); buf.append(contentsOf: innerView); buf.append("`")
                idx = endIdx + 1; continue
            }
            if quote == "\"" {
                buf.append(sc)
                if sc == "\"" { quote = nil }
                idx += 1; continue
            }
            if sc == "'" || sc == "\"" {
                quote = sc; buf.append(sc); idx += 1; continue
            }
            if idx + 1 < scalars.count, ((sc == "&" && scalars[idx + 1] == "&") || (sc == "|" && scalars[idx + 1] == "|")) {
                flushSegment(requiresLeftOperand: true, requiresRightOperand: true)
                idx += 2; continue
            }
            if sc == ";" || sc == "|" || sc == "&" || sc == "\n" {
                let prevScalar = buf.last
                let nextScalar: Unicode.Scalar? = (idx + 1 < scalars.count) ? scalars[idx + 1] : nil
                if sc == "&" && (prevScalar == ">" || prevScalar == "<" || nextScalar == ">") {
                    hasComplex = true; buf.append(sc); idx += 1; continue
                }
                if sc == "\n" || sc == "&" { hasComplex = true }
                let isPipe = (sc == "|")
                flushSegment(requiresLeftOperand: isPipe || sc == ";", requiresRightOperand: isPipe)
                idx += 1; continue
            }
            if sc == ">" || sc == "<" || sc == "(" || sc == ")" || sc == "{" || sc == "}" {
                hasComplex = true
            }
            buf.append(sc)
            idx += 1
        }
        if quote != nil { hasComplex = true }
        flushSegment(requiresLeftOperand: false, requiresRightOperand: false)

        var all = topSegments
        for expr in nestedExpressions {
            let sub = analyzeShellSyntax(expr)
            all.append(expr)
            all.append(contentsOf: sub.allSegments)
        }
        return ShellSyntaxAnalysis(topLevelSegments: topSegments, allSegments: all, hasComplexSyntax: hasComplex)
    }

    private static func extractBalancedParens(in scalars: [Unicode.Scalar], openParenAt: Int) -> (inner: String, nextIndex: Int)? {
        var depth = 0
        var quote: Unicode.Scalar?
        var idx = openParenAt
        let contentStart = openParenAt + 1
        while idx < scalars.count {
            let sc = scalars[idx]
            if let q = quote {
                if sc == "\\" && q == "\"" {
                    if idx + 1 < scalars.count { idx += 2; continue }
                } else if sc == q {
                    quote = nil
                }
            } else if sc == "'" || sc == "\"" {
                quote = sc
            } else if sc == "(" {
                depth += 1
            } else if sc == ")" {
                depth -= 1
                if depth == 0 {
                    var view = String.UnicodeScalarView()
                    if contentStart < idx { view.append(contentsOf: scalars[contentStart..<idx]) }
                    return (String(view), idx + 1)
                }
            }
            idx += 1
        }
        return nil
    }
}
