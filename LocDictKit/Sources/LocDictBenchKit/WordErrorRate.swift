import Foundation

/// Brings recognized text and reference text into the same shape before they are compared.
///
/// Case, punctuation and the way numbers are written do not count as errors: "Im Jahr 1963,"
/// and "im jahr neunzehnhundertdreiundsechzig" are equal. Number words are German.
///
/// The rules are kept stable on purpose, including their rough edges: changing them would make
/// new figures incomparable with earlier ones.
public enum TextNormalizer {
    public static func words(in text: String, spellingOutNumbers: Bool = true) -> [String] {
        var scalars = Array(text.precomposedStringWithCanonicalMapping.lowercased().unicodeScalars)
        if spellingOutNumbers { scalars = spellOutNumbers(in: removingGroupSeparators(from: scalars)) }
        return scalars.split { !isWordScalar($0) }.map { word in
            var view = String.UnicodeScalarView()
            view.append(contentsOf: word)
            return String(view)
        }
    }

    /// "1.500" and "1 500" become "1500". A separator counts only before exactly three digits.
    private static func removingGroupSeparators(from scalars: [Unicode.Scalar]) -> [Unicode.Scalar] {
        func isDigit(at index: Int) -> Bool { scalars.indices.contains(index) && Self.isDigit(scalars[index]) }
        return scalars.indices.filter { index in
            let isSeparator = [".", " ", "\u{00A0}", "\u{202F}"].contains(scalars[index])
            let separatesGroup =
                isDigit(at: index - 1) && (1...3).allSatisfy { isDigit(at: index + $0) } && !isDigit(at: index + 4)
            return !(isSeparator && separatesGroup)
        }.map { scalars[$0] }
    }

    private static func spellOutNumbers(in scalars: [Unicode.Scalar]) -> [Unicode.Scalar] {
        var result = String.UnicodeScalarView()
        func endOfDigits(from start: Int) -> Int {
            scalars[start...].firstIndex { !isDigit($0) } ?? scalars.count
        }
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if isDigit(scalar) {
                let end = endOfDigits(from: index)
                let digits = scalars[index..<end].map(digitValue)
                let fractionEnd = end < scalars.count && scalars[end] == "," ? endOfDigits(from: end + 1) : end
                if fractionEnd > end + 1 {
                    // "7,25" is read as "sieben komma zwei fünf".
                    let fraction = scalars[(end + 1)..<fractionEnd].map { GermanNumber.spelledOut([digitValue($0)]) }
                    let whole = GermanNumber.spelledOut(digits)
                    result.append(contentsOf: "\(whole) komma \(fraction.joined(separator: " "))".unicodeScalars)
                    index = fractionEnd
                } else {
                    let word = GermanNumber.spelledOut(digits, asYear: digits.count == 4)
                    result.append(contentsOf: " \(word) ".unicodeScalars)
                    index = end
                }
                continue
            }
            switch scalar {
            case "%": result.append(contentsOf: " prozent ".unicodeScalars)
            case "€": result.append(contentsOf: " euro ".unicodeScalars)
            case "$": result.append(contentsOf: " dollar ".unicodeScalars)
            case "°" where index + 1 < scalars.count && scalars[index + 1] == "c":
                result.append(contentsOf: " grad celsius ".unicodeScalars)
                index += 1
            default: result.append(scalar)
            }
            index += 1
        }
        return Array(result)
    }

    private static func isDigit(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory == .decimalNumber
    }

    private static func digitValue(_ scalar: Unicode.Scalar) -> Int {
        Int(scalar.properties.numericValue ?? 0)
    }

    private static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
            .decimalNumber, .letterNumber, .otherNumber:
            true
        default: scalar == "_"
        }
    }
}

/// Whole numbers as German words, written as one word.
enum GermanNumber {
    private static let small = [
        "null", "ein", "zwei", "drei", "vier", "fünf", "sechs", "sieben", "acht", "neun", "zehn", "elf", "zwölf",
        "dreizehn", "vierzehn", "fünfzehn", "sechzehn", "siebzehn", "achtzehn", "neunzehn",
    ]
    private static let tens = [
        "", "", "zwanzig", "dreißig", "vierzig", "fünfzig", "sechzig", "siebzig", "achtzig", "neunzig",
    ]

    /// Numbers from one million on stay digits.
    static func spelledOut(_ digits: [Int], asYear: Bool = false) -> String {
        let significant = digits.drop { $0 == 0 }
        guard significant.count <= 6 else { return significant.map(String.init).joined() }
        return spelledOut(significant.reduce(0) { $0 * 10 + $1 }, asYear: asYear)
    }

    /// `number` must be below one million. `asYear` reads 1963 as "neunzehnhundertdreiundsechzig".
    static func spelledOut(_ number: Int, asYear: Bool = false) -> String {
        switch number {
        case 1: return "eins"
        case ..<100: return belowHundred(number)
        case ..<1000:
            let (hundreds, rest) = number.quotientAndRemainder(dividingBy: 100)
            return small[hundreds] + "hundert" + (rest == 0 ? "" : spelledOut(rest))
        case 1100..<2000 where asYear:
            let (hundreds, rest) = number.quotientAndRemainder(dividingBy: 100)
            return belowHundred(hundreds) + "hundert" + (rest == 0 ? "" : belowHundred(rest))
        default:
            let (thousands, rest) = number.quotientAndRemainder(dividingBy: 1000)
            return (thousands == 1 ? "ein" : spelledOut(thousands)) + "tausend" + (rest == 0 ? "" : spelledOut(rest))
        }
    }

    private static func belowHundred(_ number: Int) -> String {
        if number < 20 { return small[number] }
        let (ten, one) = number.quotientAndRemainder(dividingBy: 10)
        return (one == 0 ? "" : small[one] + "und") + tens[ten]
    }
}

/// The smallest number of word changes that turn the reference into the recognized text.
public struct WordErrors: Sendable, Equatable {
    public var referenceWords = 0
    public var substitutions = 0
    public var deletions = 0
    public var insertions = 0
    /// The first word of the reference is missing in the recognized text (not merely misheard).
    public var lostFirstWord = false
    /// The last word of the reference is missing in the recognized text (not merely misheard).
    public var lostLastWord = false

    public var total: Int { substitutions + deletions + insertions }

    public init(reference: String, recognized: String) {
        self.init(
            reference: TextNormalizer.words(in: reference), recognized: TextNormalizer.words(in: recognized))
    }

    public init(reference: [String], recognized: [String]) {
        referenceWords = reference.count
        let table = Self.costs(reference, recognized)

        var row = reference.count
        var column = recognized.count
        while row > 0 || column > 0 {
            let cost = table[row][column]
            if row > 0, column > 0,
                cost == table[row - 1][column - 1] + Self.pairCost(reference[row - 1], recognized[column - 1])
            {
                if reference[row - 1] != recognized[column - 1] { substitutions += 1 }
                row -= 1
                column -= 1
            } else if row > 0, cost == table[row - 1][column] + Self.wordCost {
                deletions += 1
                row -= 1
            } else {
                insertions += 1
                column -= 1
            }
        }

        guard let first = reference.first, let last = reference.last else { return }
        // A word is lost when leaving it out is part of a best alignment. Exception: the text
        // still begins (or ends) with it, as in "gut gut" → "gut" or "hong kong" → "hongkong".
        lostLastWord =
            table[reference.count][recognized.count]
            == table[reference.count - 1][recognized.count] + Self.wordCost
            && recognized.last?.hasSuffix(last) != true
        let reversed = Self.costs(reference.reversed(), recognized.reversed())
        lostFirstWord =
            reversed[reference.count][recognized.count]
            == reversed[reference.count - 1][recognized.count] + Self.wordCost
            && recognized.first?.hasPrefix(first) != true
    }

    /// One word error. Far above any sum of letter differences, so those only decide between
    /// alignments with equally few word errors: "guten morgen" → "orgen" is a lost "guten" and a
    /// misheard "morgen", not the other way round.
    private static let wordCost = 1 << 32

    private static func pairCost(_ a: String, _ b: String) -> Int {
        a == b ? 0 : wordCost + letterDistance(Array(a.unicodeScalars), Array(b.unicodeScalars))
    }

    /// `result[i][j]`: cost of aligning the first `i` reference words with the first `j` recognized words.
    private static func costs(_ reference: [String], _ recognized: [String]) -> [[Int]] {
        var table = [(0...recognized.count).map { $0 * wordCost }]
        for (index, word) in reference.enumerated() {
            let above = table[index]
            var row = [above[0] + wordCost]
            row.reserveCapacity(above.count)
            for (column, other) in recognized.enumerated() {
                row.append(
                    min(
                        above[column] + pairCost(word, other),
                        above[column + 1] + wordCost,
                        row[column] + wordCost))
            }
            table.append(row)
        }
        return table
    }

    private static func letterDistance(_ a: [Unicode.Scalar], _ b: [Unicode.Scalar]) -> Int {
        var previous = Array(0...b.count)
        for (index, letter) in a.enumerated() {
            var row = [index + 1]
            for (column, other) in b.enumerated() {
                row.append(min(previous[column] + (letter == other ? 0 : 1), previous[column + 1] + 1, row[column] + 1))
            }
            previous = row
        }
        return previous[b.count]
    }
}
