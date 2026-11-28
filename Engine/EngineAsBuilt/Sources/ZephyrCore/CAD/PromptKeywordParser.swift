import Foundation

// =========================================================================
// MARK: - PromptKeywordParser
//
// Derives clickable Down-arrow options from a `[bracket]` prompt string.
// Used as the fallback layer in the dynamic-prompt resolver: explicit
// `commandTextOptions` win, the parser covers every other bracket prompt
// so no step is ever option-less.
//
// Rules (see plan Step 4):
//   * Take the LAST `[...]` group (later groups refine earlier ones).
//   * Split on `/`, trim, drop `<default>` echoes.
//   * value = text before any `(` parenthesis (e.g. `Ttr (tan tan radius)` → `Ttr`).
//   * title = full original token (parenthetical kept for display).
//   * alias = leading digit run + first contiguous A-Z run anywhere in the
//     value (`CEnter`→`CE`, `mEthod`→`E`, `eXit`→`X`, `2P`→`2P`, `Ttr`→`T`).
//     Falls back to the uppercased first letter for all-lowercase words
//     (`Second pt`→`S`).
// =========================================================================

public enum PromptKeywordParser {
    public static func options(fromPrompt prompt: String?) -> [FeatureCommandTextOption] {
        guard let prompt, !prompt.isEmpty else { return [] }
        guard let group = lastBracketGroup(in: prompt) else { return [] }
        let rawTokens = group.split(separator: "/").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        var out: [FeatureCommandTextOption] = []
        for raw in rawTokens where !raw.isEmpty {
            // Skip `<default>` echoes such as `<No>` or `<1.0>`.
            if raw.hasPrefix("<") && raw.hasSuffix(">") { continue }
            var token = raw
            // Strip a trailing `<default>` glued to a keyword (rare).
            if let lt = token.firstIndex(of: "<"), let gt = token.lastIndex(of: ">"), lt < gt {
                let inner = token[token.index(after: lt)..<gt]
                // Only strip when the bracketed part looks like a default
                // (no spaces); otherwise keep the token intact.
                if !inner.contains(" ") {
                    token = token[..<lt].trimmingCharacters(in: .whitespaces)
                    if token.isEmpty { continue }
                }
            }
            if token.isEmpty { continue }
            let title = token
            let value: String
            if let paren = token.firstIndex(of: "(") {
                value = token[..<paren].trimmingCharacters(in: .whitespaces)
            } else {
                value = token
            }
            if value.isEmpty { continue }
            let alias = deriveAlias(from: value)
            var aliases: [String] = []
            if !alias.isEmpty && alias.uppercased() != value.uppercased() {
                aliases.append(alias)
            } else if !alias.isEmpty {
                aliases.append(alias)
            }
            // Full uppercase form helps typed prefix matching (`TTR` → `Ttr`).
            let upper = value.uppercased()
            if upper != value && upper != alias.uppercased() && value.count <= 8 {
                aliases.append(upper)
            }
            out.append(FeatureCommandTextOption(
                value: value, title: title, aliases: aliases, description: ""))
        }
        return out
    }

    /// Last `[...]` group in the prompt, without the brackets.
    static func lastBracketGroup(in prompt: String) -> String? {
        guard let open = prompt.lastIndex(of: "[") else { return nil }
        let afterOpen = prompt.index(after: open)
        guard afterOpen < prompt.endIndex else { return nil }
        let rest = prompt[afterOpen...]
        guard let closeRel = rest.firstIndex(of: "]") else { return nil }
        return String(prompt[afterOpen..<closeRel])
    }

    /// Leading digits + first contiguous A-Z run anywhere in the value.
    public static func deriveAlias(from value: String) -> String {
        var idx = value.startIndex
        var digits = ""
        while idx < value.endIndex, value[idx].isNumber {
            digits.append(value[idx])
            idx = value.index(after: idx)
        }
        let remainder = String(value[idx...])
        var run = ""
        var inRun = false
        for ch in remainder {
            guard let scalar = ch.unicodeScalars.first else { continue }
            let isUpper = scalar.value >= 65 && scalar.value <= 90
            if isUpper {
                run.append(ch)
                inRun = true
            } else if inRun {
                break
            }
        }
        if !run.isEmpty { return digits + run }
        // All-lowercase or no capitals: first letter uppercased.
        if let first = remainder.trimmingCharacters(in: .whitespaces).first {
            return digits + String(first).uppercased()
        }
        return digits
    }
}
