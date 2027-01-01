import Foundation

/// Splits text for typing it as keyboard events.
///
/// Each chunk becomes one keyboard event, and an event carries at most 20 UTF-16 code units.
///
/// Chunks are evenly long instead of "as full as possible plus a remainder", because a chunk of a
/// single character is dangerous: some terminals (xterm.js, used by VS Code) forward a lone
/// character at once but longer input only after a timer, so a trailing space sent on its own
/// overtakes the text before it.
public enum TypingChunker {
    /// Returns chunks that joined together give exactly `text`.
    ///
    /// - No chunk is longer than `maxLength` UTF-16 code units. Values below 2 count as 2, the
    ///   size of the largest Unicode scalar.
    /// - No user-perceived character (emoji, flag, letter with combining marks) is cut. The only
    ///   exception is a character that is longer than `maxLength` by itself; it is divided between
    ///   Unicode scalars.
    /// - No chunk is a single character unless the limit leaves no other way.
    /// - Within these rules there are as few chunks as possible, and they are evenly long.
    public static func chunks(of text: String, maxLength: Int = 20) -> [String] {
        let limit = max(2, maxLength)
        let pieces = indivisiblePieces(of: text, limit: limit)
        guard !pieces.isEmpty else { return [] }

        // plans[i] is the best way to split everything from piece i on, found from the end.
        var plans = [Plan](repeating: .end, count: pieces.count + 1)
        for start in pieces.indices.reversed() {
            var best: Plan?
            var length = 0
            for end in (start + 1)...pieces.count {
                length += pieces[end - 1].utf16.count
                guard length <= limit else { break }
                let candidate = plans[end].preceded(byChunkOf: end - start, length: length, next: end)
                // On a tie the first candidate wins: shorter chunks come first (41 = 13 + 14 + 14).
                if best.map({ candidate.isBetter(than: $0) }) ?? true { best = candidate }
            }
            // A single piece always fits into the limit, so there is always a best plan.
            if let best { plans[start] = best }
        }

        var chunks: [String] = []
        var start = 0
        while start < pieces.count {
            let end = plans[start].next
            chunks.append(pieces[start..<end].joined())
            start = end
        }
        return chunks
    }

    /// The characters of `text`; characters longer than `limit` are divided into Unicode scalars.
    private static func indivisiblePieces(of text: String, limit: Int) -> [String] {
        text.flatMap { character in
            character.utf16.count <= limit
                ? [String(character)]
                : character.unicodeScalars.map { String($0) }
        }
    }

    private struct Plan {
        var loneCharacters: Int
        var chunkCount: Int
        /// Sum of the squared chunk lengths. For a given number of chunks it is smallest when all
        /// are equally long.
        var unevenness: Int
        /// Where the chunk after the first one starts.
        var next: Int

        static let end = Plan(loneCharacters: 0, chunkCount: 0, unevenness: 0, next: 0)

        func preceded(byChunkOf pieceCount: Int, length: Int, next: Int) -> Plan {
            Plan(
                loneCharacters: loneCharacters + (pieceCount == 1 ? 1 : 0),
                chunkCount: chunkCount + 1,
                unevenness: unevenness + length * length,
                next: next
            )
        }

        func isBetter(than other: Plan) -> Bool {
            (loneCharacters, chunkCount, unevenness)
                < (other.loneCharacters, other.chunkCount, other.unevenness)
        }
    }
}
