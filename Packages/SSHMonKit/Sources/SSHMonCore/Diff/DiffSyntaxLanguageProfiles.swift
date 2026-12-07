import Foundation

struct DiffSyntaxLanguageProfile: Sendable {
    let keywords: Set<String>
    let types: Set<String>
    let slashComments: Bool
    let hashComments: Bool
    let atAttributes: Bool
    let singleQuoteStrings: Bool
    let backtickStrings: Bool
    let pascalCaseTypes: Bool

    static func forLanguage(_ lang: DiffLanguage) -> DiffSyntaxLanguageProfile {
        switch lang {
        case .swift:
            return .init(
                keywords: [
                    "import", "public", "private", "fileprivate", "internal", "open", "final", "static",
                    "class", "struct", "enum", "actor", "protocol", "extension", "func", "init", "deinit",
                    "let", "var", "if", "else", "guard", "switch", "case", "default", "for", "in", "while",
                    "repeat", "return", "break", "continue", "throw", "throws", "rethrows", "try", "catch",
                    "do", "defer", "async", "await", "nonisolated", "isolated", "mutating", "override",
                    "weak", "nil", "true", "false", "self", "Self", "super", "where", "some", "any", "as",
                    "is", "typealias", "inout", "consuming", "borrowing"
                ],
                types: [
                    "Int", "Int32", "Int64", "UInt", "UInt8", "UInt16", "UInt32", "UInt64", "Double",
                    "Float", "Bool", "String", "Substring", "Character", "Data", "Date", "URL", "UUID",
                    "Void", "Never", "Error", "Sendable", "Codable", "Equatable", "Hashable",
                    "Identifiable", "Result", "Task", "Array", "Dictionary", "Set", "Optional"
                ],
                slashComments: true, hashComments: false, atAttributes: true,
                singleQuoteStrings: false, backtickStrings: false, pascalCaseTypes: true
            )
        case .go:
            return .init(
                keywords: [
                    "package", "import", "func", "type", "struct", "interface", "map", "chan", "var",
                    "const", "if", "else", "for", "range", "switch", "case", "default", "select", "return",
                    "break", "continue", "goto", "defer", "go", "fallthrough", "nil", "true", "false", "iota"
                ],
                types: [
                    "bool", "byte", "rune", "string", "error", "any", "int", "int8", "int16", "int32",
                    "int64", "uint", "uint8", "uint16", "uint32", "uint64", "uintptr", "float32", "float64",
                    "complex64", "complex128"
                ],
                slashComments: true, hashComments: false, atAttributes: false,
                singleQuoteStrings: true, backtickStrings: true, pascalCaseTypes: true
            )
        case .typescript, .javascript:
            return .init(
                keywords: [
                    "import", "export", "from", "default", "function", "class", "interface", "type", "enum",
                    "const", "let", "var", "if", "else", "for", "of", "in", "while", "do", "switch", "case",
                    "break", "continue", "return", "try", "catch", "finally", "throw", "new", "async",
                    "await", "yield", "extends", "implements", "public", "private", "protected", "readonly",
                    "static", "typeof", "keyof", "as", "is", "null", "undefined", "true", "false", "this", "super"
                ],
                types: [
                    "string", "number", "boolean", "void", "never", "unknown", "any", "object",
                    "symbol", "bigint", "Promise", "Record", "Array", "Map", "Set"
                ],
                slashComments: true, hashComments: false, atAttributes: true,
                singleQuoteStrings: true, backtickStrings: true, pascalCaseTypes: true
            )
        case .python:
            return .init(
                keywords: [
                    "import", "from", "as", "def", "class", "return", "yield", "if", "elif", "else", "for",
                    "in", "while", "break", "continue", "pass", "try", "except", "finally", "raise", "with",
                    "lambda", "async", "await", "and", "or", "not", "is", "None", "True", "False",
                    "global", "nonlocal", "assert", "del", "match", "case"
                ],
                types: [
                    "int", "float", "str", "bool", "bytes", "list", "dict", "set", "tuple",
                    "object", "Any", "Optional", "Union", "Callable"
                ],
                slashComments: false, hashComments: true, atAttributes: true,
                singleQuoteStrings: true, backtickStrings: false, pascalCaseTypes: true
            )
        case .rust:
            return .init(
                keywords: [
                    "use", "mod", "pub", "crate", "super", "self", "Self", "fn", "struct", "enum", "trait",
                    "impl", "type", "const", "static", "let", "mut", "ref", "if", "else", "match", "for",
                    "in", "while", "loop", "break", "continue", "return", "where", "async", "await", "move",
                    "unsafe", "extern", "dyn", "as", "true", "false"
                ],
                types: [
                    "bool", "char", "str", "i8", "i16", "i32", "i64", "i128", "isize", "u8", "u16", "u32",
                    "u64", "u128", "usize", "f32", "f64", "String", "Vec", "Option", "Result", "Box", "Arc", "Rc"
                ],
                slashComments: true, hashComments: false, atAttributes: false,
                singleQuoteStrings: false, backtickStrings: false, pascalCaseTypes: true
            )
        case .shell:
            return .init(
                keywords: [
                    "if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while", "until", "case",
                    "esac", "function", "return", "exit", "local", "export", "readonly", "unset", "set",
                    "shift", "source", "true", "false", "break", "continue"
                ],
                types: [],
                slashComments: false, hashComments: true, atAttributes: false,
                singleQuoteStrings: true, backtickStrings: true, pascalCaseTypes: false
            )
        case .c, .cpp:
            return .init(
                keywords: [
                    "if", "else", "for", "while", "do", "switch", "case", "default", "break", "continue",
                    "return", "goto", "struct", "union", "enum", "typedef", "const", "static", "extern",
                    "inline", "volatile", "sizeof", "class", "namespace", "using", "template", "typename",
                    "public", "private", "protected", "virtual", "override", "final", "constexpr",
                    "noexcept", "auto", "new", "delete", "nullptr", "NULL", "true", "false", "try", "catch", "throw"
                ],
                types: [
                    "void", "bool", "char", "short", "int", "long", "float", "double", "signed", "unsigned",
                    "size_t", "ssize_t", "int8_t", "int16_t", "int32_t", "int64_t", "uint8_t", "uint16_t",
                    "uint32_t", "uint64_t", "std"
                ],
                slashComments: true, hashComments: false, atAttributes: false,
                singleQuoteStrings: true, backtickStrings: false, pascalCaseTypes: false
            )
        default:
            return .init(
                keywords: [], types: [], slashComments: false, hashComments: false, atAttributes: false,
                singleQuoteStrings: false, backtickStrings: false, pascalCaseTypes: false
            )
        }
    }
}
