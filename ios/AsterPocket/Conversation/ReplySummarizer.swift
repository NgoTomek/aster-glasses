// ReplySummarizer: tells a C2 echo from the wearer's speech. Owner: C. Pure functions, no UI or
// SDK imports.
//
// Build A (STABILITY_SPEC §5.3): the transcript-card contingency (`lines(from:)` behind the
// internal flag `transcriptCardsFallback`) is deleted; `CardFallback` replaces it. Only the C2
// echo helpers remain.

import Foundation

enum ReplySummarizer {
    /// Normalises text for echo comparison (lowercase letters/digits/spaces only).
    static func normalized(_ text: String) -> String {
        let scalars = text.lowercased().unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(scalars).split(separator: " ").joined(separator: " ")
    }

    /// True when `heard` (a speech final) is mostly contained in `spoken`
    /// (recent assistant output): the C2 recogniser may hear the reply audio.
    static func looksLikeEcho(heard: String, spoken: String) -> Bool {
        let h = normalized(heard)
        let s = normalized(spoken)
        guard h.count >= 6, !s.isEmpty else { return false }
        if s.contains(h) { return true }
        let heardWords = h.split(separator: " ")
        guard heardWords.count >= 3 else { return false }
        let spokenWords = Set(s.split(separator: " "))
        let overlap = heardWords.filter { spokenWords.contains($0) }.count
        return Double(overlap) / Double(heardWords.count) >= 0.8
    }
}
