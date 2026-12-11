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

    static func emails(in text: String) -> [SensitiveTextMatch] {
        text.ranges(of: #/[A-Za-z0-9._%+\-]+@[A-Za-z0-9\-]+(?:\.[A-Za-z0-9\-]+)*\.[A-Za-z]{2,}/#)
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

    /// 13–19 digits, optionally grouped by single spaces or dashes, passing the Luhn check.
    static func cardNumbers(in text: String) -> [SensitiveTextMatch] {
        text.ranges(of: #/\d(?:[ \-]?\d){12,18}/#)
            .filter { !isInsideLargerNumber($0, in: text) && isLuhnValid(text[$0].filter(\.isASCIIDigit)) }
            .map { SensitiveTextMatch(kind: .cardNumber, range: $0) }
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

    /// Known vendor prefixes, plus long mixed-case alphanumeric strings with high entropy.
    static func apiKeys(in text: String) -> [SensitiveTextMatch] {
        let prefixed: [Regex<Substring>] = [
            #/\b(?:sk|pk|rk)_(?:live|test)_[A-Za-z0-9]{16,}/#,
            #/\bgh[pousr]_[A-Za-z0-9]{36,}/#,
            #/\bgithub_pat_[A-Za-z0-9_]{22,}/#,
            #/\b(?:AKIA|ASIA)[0-9A-Z]{16}\b/#,
            #/\bxox[abprs]-[A-Za-z0-9\-]{10,}/#,
            #/\bAIza[0-9A-Za-z_\-]{35}/#,
        ]
        let known = prefixed.flatMap { text.ranges(of: $0) }
        let generic = text.ranges(of: #/[A-Za-z0-9_\-+\/=]{32,}/#).filter { range in
            !known.contains { $0.overlaps(range) } && isHighEntropyToken(text[range])
        }
        return (known + generic).map { SensitiveTextMatch(kind: .apiKey, range: $0) }
    }

    /// Mixed upper, lower and digits, and ≥ 3.5 bits/char Shannon entropy. Excludes hex hashes,
    /// long words and URL slugs.
    static func isHighEntropyToken(_ token: Substring) -> Bool {
        guard token.contains(where: \.isUppercase),
              token.contains(where: \.isLowercase),
              token.contains(where: \.isASCIIDigit) else { return false }
        var counts: [Character: Int] = [:]
        for character in token { counts[character, default: 0] += 1 }
        let length = Double(token.count)
        let entropy = counts.values.reduce(0.0) { sum, count in
            let p = Double(count) / length
            return sum - p * log2(p)
        }
        return entropy >= 3.5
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
