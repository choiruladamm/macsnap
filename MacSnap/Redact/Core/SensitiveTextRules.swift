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

    /// Tolerates one space around domain dots (OCR often reads `example. com`); the TLD must be
    /// all lower or all upper case so a following sentence isn't pulled in. Skips asset names
    /// like `icon@2x.png`.
    static func emails(in text: String) -> [SensitiveTextMatch] {
        text.ranges(of: #/[A-Za-z0-9._%+\-]+@[A-Za-z0-9\-]+(?: ?\. ?[A-Za-z0-9\-]+)* ?\. ?(?:[a-z]{2,}|[A-Z]{2,})/#)
            .filter { text[$0].wholeMatch(of: #/.*@\d+(?:\.\d+)?x\..*/#) == nil }
            .map { SensitiveTextMatch(kind: .email, range: $0) }
    }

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
            .filter { range in
                let digits = text[range].filter(\.isASCIIDigit).count
                return (7...15).contains(digits) && !isInsideLargerNumber(range, in: text)
            }
            .map { SensitiveTextMatch(kind: .phoneNumber, range: $0) }
    }

    // MARK: - Card

    /// 13–19 digits passing the Luhn check. A digit run (`\d+` groups joined by single spaces or
    /// dashes) is tried as every span of whole groups, so neighbours like `12/28`, a year or a
    /// quantity don't hide the card. Card layouts (4-4-4-4, 4-4-4-4-3, Amex 4-6-5, compact) win
    /// over other spans, then longer, then earlier ones.
    static func cardNumbers(in text: String) -> [SensitiveTextMatch] {
        var accepted: [Range<String.Index>] = []
        for run in text.ranges(of: #/\d+(?:[ \-]\d+)*/#) {
            let groups = text[run].ranges(of: #/\d+/#)
            var spans: [(range: Range<String.Index>, digits: Int, isCardLayout: Bool)] = []
            for first in groups.indices {
                var lengths: [Int] = []
                for last in first..<groups.count {
                    lengths.append(text.distance(from: groups[last].lowerBound, to: groups[last].upperBound))
                    let digits = lengths.reduce(0, +)
                    if digits > 19 { break }
                    guard digits >= 13 else { continue }
                    let range = groups[first].lowerBound..<groups[last].upperBound
                    spans.append((range, digits, cardLayouts.contains(lengths)))
                }
            }
            spans.sort { lhs, rhs in
                if lhs.isCardLayout != rhs.isCardLayout { return lhs.isCardLayout }
                if lhs.digits != rhs.digits { return lhs.digits > rhs.digits }
                return lhs.range.lowerBound < rhs.range.lowerBound
            }
            for span in spans where !accepted.contains(where: { $0.overlaps(span.range) })
                && !isInsideLargerNumber(span.range, in: text)
                && isLuhnValid(text[span.range].filter(\.isASCIIDigit)) {
                accepted.append(span.range)
            }
        }
        return accepted.map { SensitiveTextMatch(kind: .cardNumber, range: $0) }
    }

    private static let cardLayouts: Set<[Int]> = Set([[4, 4, 4, 4], [4, 4, 4, 4, 3], [4, 6, 5]] + (13...19).map { [$0] })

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
        text.ranges(of: #/\b[A-Z]{2}\d{2}(?: ?[A-Z0-9]{1,4}){3,8}\b/#).compactMap { range in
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
        for range in prefixed.flatMap({ text.ranges(of: $0) }) where !known.contains(where: { $0.overlaps(range) }) {
            known.append(range)
        }
        let generic = text.ranges(of: #/[A-Za-z0-9_\-+=]{32,}/#).filter { range in
            !known.contains { $0.overlaps(range) } && isHighEntropyToken(text[range])
        }
        return (known + generic).map { SensitiveTextMatch(kind: .apiKey, range: $0) }
    }

    /// Random-looking: upper, lower and at least 3 digits (≥ 8%), no lowercase run of 6+
    /// (camelCase words, paths), and ≥ 4 bits/char Shannon entropy. Excludes hex hashes and
    /// code identifiers like `makeCompositionInstructionV2ForTrack`.
    static func isHighEntropyToken(_ token: Substring) -> Bool {
        let digitCount = token.filter(\.isASCIIDigit).count
        guard token.contains(where: \.isUppercase),
              token.contains(where: \.isLowercase),
              digitCount >= max(3, token.count * 8 / 100),
              !token.contains(#/[a-z]{6,}/#) else { return false }
        var counts: [Character: Int] = [:]
        for character in token { counts[character, default: 0] += 1 }
        let length = Double(token.count)
        let entropy = counts.values.reduce(0.0) { sum, count in
            let p = Double(count) / length
            return sum - p * log2(p)
        }
        return entropy >= 4.0
    }

    /// True when the match is a fragment of a longer number, decimal or grouped amount
    /// (a digit, or `.`/`,` then digit, right before or after it).
    private static func isInsideLargerNumber(_ range: Range<String.Index>, in text: String) -> Bool {
        if range.lowerBound > text.startIndex {
            let before = text[text.index(before: range.lowerBound)]
            if before.isASCIIDigit || before == "." || before == "," { return true }
        }
        guard range.upperBound < text.endIndex else { return false }
        let after = text[range.upperBound]
        if after.isASCIIDigit { return true }
        let next = text.index(after: range.upperBound)
        return (after == "." || after == ",") && next < text.endIndex && text[next].isASCIIDigit
    }
}

private extension Character {
    nonisolated var isASCIIDigit: Bool { isASCII && isNumber }
}
