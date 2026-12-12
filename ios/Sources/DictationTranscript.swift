import Foundation

struct DictationTranscript {
    private struct Hypothesis {
        let text: String
        let letters: String
        let audioRange: Range<TimeInterval>?
        let receivedAt: TimeInterval
    }

    private let initialDraft: String
    private var finished: [String] = []
    private var retained: [String] = []
    private var live: Hypothesis?

    init(after draft: String = "") { initialDraft = draft }

    var hasLiveText: Bool { live != nil || !retained.isEmpty }

    var text: String {
        let speech = Self.join(finished + retained + (live.map { [$0.text] } ?? []))
        if initialDraft.isEmpty { return speech }
        return speech.isEmpty ? initialDraft : initialDraft + "\n" + speech
    }

    mutating func update(_ value: String, audioRange: Range<TimeInterval>? = nil, at receivedAt: TimeInterval) {
        var next = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !next.isEmpty else { return }
        if let previous = live, receivedAt < previous.receivedAt { return }

        let previousRange = live?.audioRange
        let hasNewAudio = if let audioRange, let previousRange {
            audioRange.lowerBound >= previousRange.upperBound + 0.18
        } else { false }
        if !hasNewAudio, !retained.isEmpty {
            // Some engines resume reporting their full transcript after a partial reset.
            let alreadyRetained = Self.significant(retained.joined())
            let nextLetters = Self.significant(next)
            if !alreadyRetained.isEmpty, nextLetters.hasPrefix(alreadyRetained),
               nextLetters.count > alreadyRetained.count {
                next = Self.droppingSignificantPrefix(alreadyRetained.count, from: next)
            }
        }

        let nextLetters = Self.significant(next)
        guard !nextLetters.isEmpty else { return }
        let update = Hypothesis(text: next, letters: nextLetters, audioRange: audioRange, receivedAt: receivedAt)
        guard let previous = live else { live = update; return }

        if hasNewAudio {
            retained.append(previous.text)
        } else if nextLetters.hasPrefix(previous.letters) {
            live = update
            return
        } else {
            let overlap = zip(previous.letters, nextLetters).prefix { $0 == $1 }.count
            let pause = receivedAt - previous.receivedAt >= 0.7
            let hasSameAudio = if let audioRange, let previousRange {
                abs(audioRange.lowerBound - previousRange.lowerBound) < 0.12 && audioRange.overlaps(previousRange)
            } else { false }
            let endedSentence = previous.text.last.map(Self.sentenceEndings.contains) == true
            let shortened = previous.letters.hasPrefix(nextLetters)
            let commonEnd = zip(previous.letters.reversed(), nextLetters.reversed()).prefix { $0 == $1 }.count
            let changed = max(previous.letters.count, nextLetters.count) - overlap - commonEnd
            let startedNewSentence = endedSentence || (!shortened && min(previous.letters.count, nextLetters.count) >= 3 && changed >= 3)
            if pause && startedNewSentence && !hasSameAudio {
                retained.append(previous.text)
            } else if shortened {
                // A shorter partial is often a retraction before the result catches up.
                return
            } else if !hasSameAudio && overlap == 0 && (pause || previous.letters.count >= 4) {
                let suffix = Self.overlappingSuffix(previous.letters, nextLetters)
                if suffix >= 2 {
                    let combined = Self.droppingSignificantSuffix(suffix, from: previous.text) + next
                    live = Hypothesis(text: combined, letters: Self.significant(combined),
                                      audioRange: previousRange, receivedAt: receivedAt)
                    return
                }
                retained.append(previous.text)
            }
        }
        live = update
    }

    mutating func finishRequest() {
        finished.append(contentsOf: retained)
        retained.removeAll(keepingCapacity: true)
        if let live { finished.append(live.text) }
        live = nil
    }

    private static let sentenceEndings: Set<Character> = ["。", "！", "？", ".", "!", "?", "；", ";", "…"]

    private static func join(_ pieces: [String]) -> String {
        var result = ""
        for piece in pieces {
            if let end = result.last, !end.isPunctuation && !end.isWhitespace { result += "。" }
            result += piece
        }
        return result
    }

    private static func isSignificant(_ c: Character) -> Bool {
        !c.isPunctuation && !c.isWhitespace
    }

    private static func significant(_ text: String) -> String {
        String(text.filter(isSignificant)).lowercased()
    }

    private static func overlappingSuffix(_ previous: String, _ next: String) -> Int {
        let limit = min(previous.count - 1, next.count - 1, 64)
        guard limit >= 2 else { return 0 }
        return stride(from: limit, through: 2, by: -1).first { previous.suffix($0) == next.prefix($0) } ?? 0
    }

    private static func droppingSignificantPrefix(_ count: Int, from text: String) -> String {
        var remaining = count
        let tail = text.drop { character in
            if !isSignificant(character) { return true }
            guard remaining > 0 else { return false }
            remaining -= 1
            return true
        }
        return String(tail)
    }

    private static func droppingSignificantSuffix(_ count: Int, from text: String) -> String {
        String(droppingSignificantPrefix(count, from: String(text.reversed())).reversed())
    }
}
