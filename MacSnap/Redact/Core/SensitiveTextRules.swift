import Foundation

/// Pure pattern rules for sensitive text: emails, phone numbers, Luhn-valid card numbers,
/// API keys/tokens and mod-97-valid IBANs. Overlapping hits keep the stronger kind
/// (IBAN, card, key, email, phone, in that order).
nonisolated enum SensitiveTextRules {
    static func matches(in text: String) -> [SensitiveTextMatch] {
        let candidates = ibans(in: text) + cardNumbers(in: text) + apiKeys(in: text)
            + emails(in: text) + phoneNumbers(in: text)
        var accepted: [SensitiveTextMatch] = []
        for candidate in candidates where !accepted.contains(where: { $0.range.overlaps(candidate.range) }) {
            accepted.append(candidate)
        }
        return accepted.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    // MARK: - Email

    /// Plain addresses in any letter case. OCR often reads `example. com`, so a spaced dot is also
    /// accepted, but only before a common lowercase TLD that isn't followed by more letters
    /// (`ops@example. com` yes, `ops@example. then` / `dev@team. OK` no). Skips asset names like
    /// `icon@2x.png`.
    static func emails(in text: String) -> [SensitiveTextMatch] {
        let plain = text.ranges(of: #/[A-Za-z0-9._%+\-]+@[A-Za-z0-9\-]+(?:\.[A-Za-z0-9\-]+)*\.[A-Za-z]{2,}/#)
        let spaced = text.ranges(of: #/[A-Za-z0-9._%+\-]+@[A-Za-z0-9\-]+(?: ?\. ?[A-Za-z0-9\-]+)* ?\. ?([a-z]{2,4})(?![A-Za-z])/#)
            .filter { range in
                guard text[range].contains(" "), let tld = text[range].split(separator: ".").last else { return false }
                return spacedEmailTLDs.contains(tld.trimmingCharacters(in: .whitespaces))
                    && !plain.contains { $0.overlaps(range) }
            }
        return (plain + spaced)
            .filter { text[$0].wholeMatch(of: #/.*@\d+(?:\.\d+)?x\..*/#) == nil }
            .map { SensitiveTextMatch(kind: .email, range: $0) }
    }

    private static let spacedEmailTLDs: Set<String> = [
        "com", "org", "net", "io", "dev", "co", "app", "edu", "gov",
        "uk", "us", "de", "fr", "nl", "be", "ch", "at", "it", "es", "se", "dk", "fi", "pl", "cz",
        "ie", "pt", "jp", "cn", "kr", "tw", "hk", "sg", "my", "id", "ph", "th", "vn", "in", "au",
        "nz", "ca", "br", "mx", "ar", "cl", "za", "ae", "ru", "ua", "tr", "il",
    ]

    // MARK: - Phone

    /// International (`+` country code) and common local formats: NANP `555-010-0100`,
    /// `(555) 010-0100`, and trunk-prefixed `020 7946 0958`. Needs separators in local form,
    /// so bare numbers, dates, prices and versions stay out.
    static func phoneNumbers(in text: String) -> [SensitiveTextMatch] {
        let patterns: [Regex<Substring>] = [
            #/\+\d{1,3}(?:[ .\-]?\(?\d{1,4}\)?){1,5}/#,
            #/\(\d{2,4}\)[ .\-]?\d{3,4}[ .\-]\d{3,4}/#,
            #/\d{3}[ .\-]\d{3}[ .\-]\d{4}/#,
            #/0\d{1,4}[ \-]\d{3,4}[ \-]\d{3,4}/#,
        ]
        return patterns.flatMap { text.ranges(of: $0) }
            .compactMap { range -> Range<String.Index>? in
                // A greedy match can swallow a following number (`+62 812 3456 7890 12950`):
                // drop trailing groups until it fits a phone's 15 digits.
                var range = range
                while text[range].filter(\.isASCIIDigit).count > 15,
                      let cut = text[range].lastIndex(where: { " .-".contains($0) }) {
                    range = range.lowerBound..<cut
                }
                let digits = text[range].filter(\.isASCIIDigit).count
                return (7...15).contains(digits) && !isInsideLargerNumber(range, in: text) ? range : nil
            }
            .map { SensitiveTextMatch(kind: .phoneNumber, range: $0) }
    }

    // MARK: - Card

    /// Luhn-valid numbers in a card layout (4-4-4-4, 4-4-4-4-3, Amex 4-6-5, or 13–19 digits
    /// compact) that start with a real issuer prefix. Neighbouring numbers don't matter: a missed
    /// card is worse than an extra box. Digit groups joined by whitespace (any amount or kind) or
    /// a single dash form a run; dates, times, amounts, `#id` numbers and digits touching letters
    /// (hex hashes) stay out of runs. A card is rejected only inside a pure digit table: at least
    /// two more 4-digit groups both before and after it, six 4-digit groups (an edge year
    /// excepted), or a run of 7+ groups.
    /// OCR that splits a number into separate text boxes (table cells) is not joined.
    static func cardNumbers(in text: String) -> [SensitiveTextMatch] {
        let excluded = cardContextExclusions.flatMap { text.ranges(of: $0) }
        var runs: [[Range<String.Index>]] = []
        var previousEnd: String.Index?
        for group in text.ranges(of: #/\d+/#) {
            let touchesLetter = (group.lowerBound > text.startIndex && text[text.index(before: group.lowerBound)].isLetter)
                || (group.upperBound < text.endIndex && text[group.upperBound].isLetter)
            if touchesLetter || excluded.contains(where: { $0.overlaps(group) }) {
                previousEnd = nil
                continue
            }
            let gap = previousEnd.map { text[$0..<group.lowerBound] }
            if let gap, gap == "-" || (!gap.isEmpty && gap.allSatisfy(\.isWhitespace)) {
                runs[runs.count - 1].append(group)
            } else {
                runs.append([group])
            }
            previousEnd = group.upperBound
        }

        var accepted: [Range<String.Index>] = []
        for groups in runs where groups.count < 7 {
            let lengths = groups.map { text.distance(from: $0.lowerBound, to: $0.upperBound) }
            // Six 4-digit groups is a table row, unless an edge group is a year (`Txn 2026 1203 …`).
            let edgeYears = Set([groups.startIndex, groups.endIndex - 1]).filter {
                text[groups[$0]].wholeMatch(of: #/(?:19|20)\d{2}/#) != nil
            }.count
            guard lengths.count(where: { $0 == 4 }) - edgeYears < 6 else { continue }
            for layout in cardLayouts {
                for first in groups.indices where first + layout.count <= groups.count {
                    let last = first + layout.count - 1
                    guard Array(lengths[first...last]) == layout else { continue }
                    let fourDigitBefore = lengths[..<first].reversed().prefix { $0 == 4 }.count
                    let fourDigitAfter = lengths[(last + 1)...].prefix { $0 == 4 }.count
                    let range = groups[first].lowerBound..<groups[last].upperBound
                    let digits = text[range].filter(\.isASCIIDigit)
                    guard fourDigitBefore < 2 || fourDigitAfter < 2,
                          !accepted.contains(where: { $0.overlaps(range) }),
                          !isInsideLargerNumber(range, in: text),
                          hasIssuerPrefix(digits),
                          isLuhnValid(digits) else { continue }
                    accepted.append(range)
                }
            }
        }
        return accepted.map { SensitiveTextMatch(kind: .cardNumber, range: $0) }
    }

    /// Longest first, so a 19-digit 4-4-4-4-3 wins over its 4-4-4-4 prefix.
    private static let cardLayouts: [[Int]] = ([[4, 4, 4, 4, 3], [4, 4, 4, 4], [4, 6, 5]] + (13...19).map { [$0] })
        .sorted { $0.reduce(0, +) > $1.reduce(0, +) }

    /// Visa 4; Mastercard 51–55, 2221–2720; Amex 34, 37; Discover 6011, 644–649, 65;
    /// JCB 3528–3589; Diners 300–305, 36, 38; UnionPay 62.
    static func hasIssuerPrefix(_ digits: String) -> Bool {
        func prefix(_ count: Int) -> Int { Int(digits.prefix(count)) ?? -1 }
        return digits.hasPrefix("4")
            || (51...55).contains(prefix(2)) || (2221...2720).contains(prefix(4))
            || [34, 37, 36, 38, 62, 65].contains(prefix(2))
            || prefix(4) == 6011 || (644...649).contains(prefix(3))
            || (3528...3589).contains(prefix(4)) || (300...305).contains(prefix(3))
    }

    /// Number shapes that are context, not digit groups of a card or table.
    /// (Computed: `Regex` isn't `Sendable`, so it can't be a shared static.)
    private static var cardContextExclusions: [Regex<Substring>] {
        [
            #/\d{4}-\d{1,2}-\d{1,2}/#,                  // 2026-12-01
            #/\d{1,2}[\/.]\d{1,2}[\/.]\d{2,4}/#,        // 12/01/2026, 01.12.2026
            #/\d{1,2}:\d{2}(?::\d{2})?/#,              // 14:32
            #/\d{1,3}(?:[.,]\d{3})+(?:[.,]\d{1,2})?|\d+[.,]\d{1,2}(?![\d\/])/#, // 1.250.000, 1,299.00, 49.00 (not `…,12/28`)
            #/#\d+/#,                                   // #1042
        ]
    }

    static func isLuhnValid(_ digits: String) -> Bool {
        let values = digits.compactMap(\.wholeNumberValue)
        guard values.count == digits.count, (13...19).contains(values.count) else { return false }
        var sum = 0
        for (offset, value) in values.reversed().enumerated() {
            let doubled = offset.isMultiple(of: 2) ? value : value * 2
            sum += doubled > 9 ? doubled - 9 : doubled
        }
        return sum.isMultiple(of: 10)
    }

    // MARK: - IBAN

    /// Country code + check digits + BBAN, compact or in groups of four. When a greedy match
    /// swallows trailing uppercase words, trailing groups are dropped until mod-97 passes.
    static func ibans(in text: String) -> [SensitiveTextMatch] {
        text.ranges(of: #/\b[A-Z]{2}\d{2}(?: ?[A-Z0-9]{1,4}){3,8}\b/#.wordBoundaryKind(.simple)).compactMap { range in
            var end = range.upperBound
            while true {
                let candidate = text[range.lowerBound..<end]
                if isIBANValid(candidate.filter { $0 != " " }) {
                    return SensitiveTextMatch(kind: .iban, range: range.lowerBound..<end)
                }
                guard let space = candidate.lastIndex(of: " "),
                      candidate.distance(from: candidate.startIndex, to: space) >= 15 else { return nil }
                end = space
            }
        }
    }

    static func isIBANValid(_ compact: String) -> Bool {
        guard (15...34).contains(compact.count),
              compact.allSatisfy({ $0.isASCIIDigit || ("A"..."Z").contains($0) }) else { return false }
        let rearranged = compact.dropFirst(4) + compact.prefix(4)
        var remainder = 0
        for character in rearranged {
            // Letters expand to two digits (A = 10 … Z = 35).
            let value = character.isASCIIDigit
                ? Int(String(character))!
                : Int(character.asciiValue! - Character("A").asciiValue!) + 10
            remainder = (remainder * (value > 9 ? 100 : 10) + value) % 97
        }
        return remainder == 1
    }

    // MARK: - API keys and tokens

    /// Known vendor prefixes, plus long random-looking strings (see `isHighEntropyToken`).
    static func apiKeys(in text: String) -> [SensitiveTextMatch] {
        let prefixed: [Regex<Substring>] = [
            #/\b(?:sk|pk|rk)_(?:live|test)_[A-Za-z0-9]{16,}/#,
            #/\bsk-(?:proj-)?[A-Za-z0-9_\-]{32,}/#,
            #/\bgh[pousr]_[A-Za-z0-9]{36,}/#,
            #/\bgithub_pat_[A-Za-z0-9_]{22,}/#,
            #/\bglpat-[A-Za-z0-9_\-]{20,}/#,
            #/\bwhsec_[A-Za-z0-9+\/=]{24,}/#,
            #/\b(?:AKIA|ASIA)[0-9A-Z]{16}\b/#,
            #/\bxox[abprs]-[A-Za-z0-9\-]{10,}/#,
            #/\bxapp-[A-Za-z0-9\-]{10,}/#,
            #/\bAIza[0-9A-Za-z_\-]{35}/#,
        ]
        var known: [Range<String.Index>] = []
        // Simple word boundaries: Unicode rules don't break at `:`/`.` between letters (`key:AKIA…`).
        for range in prefixed.flatMap({ text.ranges(of: $0.wordBoundaryKind(.simple)) }) where !known.contains(where: { $0.overlaps(range) }) {
            known.append(range)
        }
        // Hex secrets (`openssl rand -hex 32`) after a KEY/SECRET/TOKEN/PASSWORD label or `Bearer`.
        // Unlabelled hex stays out, so git SHAs and checksums aren't flagged.
        let labelledHex = text.matches(of: #/(?i:(?:key|secret|token|passw(?:or)?d|pwd)[A-Za-z0-9_\-]*["']?\s*[:=]\s*["']?|bearer\s+)([0-9A-Fa-f]{32,})(?![0-9A-Za-z])/#)
        for match in labelledHex where !known.contains(where: { $0.overlaps(match.output.1.startIndex..<match.output.1.endIndex) }) {
            known.append(match.output.1.startIndex..<match.output.1.endIndex)
        }
        let generic = text.ranges(of: #/[A-Za-z0-9_\-+\/=.]{32,}/#).compactMap { range -> Range<String.Index>? in
            guard !known.contains(where: { $0.overlaps(range) }) else { return nil }
            // Swift mangled symbols (`$s7MacSnap…`, `_$s…`) in backtraces and crash logs.
            if range.lowerBound > text.startIndex, text[text.index(before: range.lowerBound)] == "$" { return nil }
            // Subresource-integrity hashes (`sha512-…`) are public checksums.
            if text[range].prefixMatch(of: #/sha(?:1|256|384|512)-/#) != nil { return nil }
            // Sentence punctuation isn't part of the token; file names aren't secrets.
            var value = text[range].trimmingPrefix(while: { $0 == "." })
            while value.last == "." { value = value.dropLast() }
            if value.wholeMatch(of: #/.+\.(?i:jpe?g|png|gif|heic|tiff?|webp|mov|mp4|m4v|pdf|txt|log|md|json|ya?ml|plist|swift|js|ts|css|html?|zip|dmg|pkg|woff2?)/#) != nil {
                return nil
            }
            // `LABEL=secret`: judge and cover only the secret.
            if let labelled = value.wholeMatch(of: #/[A-Za-z][A-Za-z0-9_\-]*=([^=].*)/#) {
                value = labelled.1
            }
            return isRandomSecret(value) ? value.startIndex..<value.endIndex : nil
        }
        return (known + generic).map { SensitiveTextMatch(kind: .apiKey, range: $0) }
    }

    /// The token, or one of its `_`/`-`/`.` segments with any leading camelCase words removed
    /// (`prodApiToken…`, `stagingSecretKey_…`), is a random-looking run of 16+ characters.
    static func isRandomSecret(_ token: Substring) -> Bool {
        guard lengthPrefixedIdentifierCount(token) < 3 else { return false }
        if isHighEntropyToken(token) { return true }
        guard !isPathLike(token) else { return false }
        for segment in token.split(whereSeparator: { "_-.".contains($0) }) {
            var candidate = segment
            if let words = segment.prefixMatch(of: #/(?:[A-Z]?[a-z]+)+/#) {
                candidate = segment[words.range.upperBound...]
            }
            for piece in [segment, candidate] where piece.count >= 16 && isHighEntropyToken(piece) {
                return true
            }
        }
        return false
    }

    /// Swift-mangling-style `<length><Name>` pieces (`7MacSnap`, `23SensitiveRegionDetector`,
    /// `7regions`): a number ≥ 5 followed by exactly that many camelCase-word letters.
    static func lengthPrefixedIdentifierCount(_ token: Substring) -> Int {
        token.matches(of: #/(\d+)([A-Za-z]+)/#).count { match in
            guard let length = Int(match.1), length >= 5, match.2.count >= length else { return false }
            return match.2.prefix(length).wholeMatch(of: #/[A-Z]?[a-z]+(?:[A-Z][a-z]+)*/#) != nil
        }
    }

    /// Random-looking: upper and lower case and a digit, ≥ 4 bits/char Shannon entropy, and not
    /// made of words. Word-likeness rejects code identifiers (`makeCompositionInstructionV2`),
    /// paths (`/Users/…`, `src/components/…`) and constants; hex hashes and UUIDs lack mixed case.
    static func isHighEntropyToken(_ token: Substring) -> Bool {
        guard token.contains(where: \.isUppercase),
              token.contains(where: \.isLowercase),
              token.contains(where: \.isASCIIDigit),
              !isPathLike(token),
              wordCoverage(token) < 0.6 else { return false }
        var counts: [Character: Int] = [:]
        for character in token { counts[character, default: 0] += 1 }
        let length = Double(token.count)
        let entropy = counts.values.reduce(0.0) { sum, count in
            let p = Double(count) / length
            return sum - p * log2(p)
        }
        // Short pieces can't reach 4 bits/char: allow 0.9 below the maximum, log2(length).
        return entropy >= min(4.0, log2(length) - 0.9)
    }

    /// Share of characters in word-shaped runs (`Word`, `word`) of four or more letters. Random
    /// base62/base64 keeps this low; camelCase identifiers are mostly words.
    static func wordCoverage(_ token: Substring) -> Double {
        let wordCharacters = token.ranges(of: #/[A-Z]?[a-z]{3,}/#)
            .map { token.distance(from: $0.lowerBound, to: $0.upperBound) }
            .filter { $0 >= 4 }
            .reduce(0, +)
        return Double(wordCharacters) / Double(max(1, token.count))
    }

    /// Starts with `/` or has an all-lowercase segment between slashes (`src`, `index`).
    /// Base64 secrets with `/` (`wJalrXUtnFEMI/K7MDENG/…`) have mixed-case segments.
    private static func isPathLike(_ token: Substring) -> Bool {
        guard token.contains("/") else { return false }
        return token.hasPrefix("/")
            || token.split(separator: "/").contains { $0.count >= 3 && $0.allSatisfy(\.isLowercase) }
    }

    /// True when the match is a fragment of a longer number, decimal or grouped amount
    /// (a digit, or a digit then `.`/`,`, right before it; a digit, or `.` then a digit, after it).
    private static func isInsideLargerNumber(_ range: Range<String.Index>, in text: String) -> Bool {
        if range.lowerBound > text.startIndex {
            let beforeIndex = text.index(before: range.lowerBound)
            let before = text[beforeIndex]
            if before.isASCIIDigit { return true }
            // `1,4242…` is a fragment; `Doe,4242…` (CSV) and `Telp.0812…` aren't.
            if (before == "." || before == ","), beforeIndex > text.startIndex,
               text[text.index(before: beforeIndex)].isASCIIDigit { return true }
        }
        guard range.upperBound < text.endIndex else { return false }
        let after = text[range.upperBound]
        if after.isASCIIDigit { return true }
        let next = text.index(after: range.upperBound)
        // A decimal point continues the number; a comma after a card or phone is a CSV
        // separator (`…4242,12/28`), not a decimal.
        return after == "." && next < text.endIndex && text[next].isASCIIDigit
    }
}

private extension Character {
    nonisolated var isASCIIDigit: Bool { isASCII && isNumber }
}
