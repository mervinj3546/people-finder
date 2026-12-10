import Accelerate

/// How a photo's faces are compared against one or more people.
enum MatchMode: String, CaseIterable, Identifiable {
    case any = "Any of them"
    case together = "All together"
    var id: String { rawValue }
}

/// Scores one photo. Kept free of UI state so it can be tested on its own.
enum MatchScorer {
    /// - Parameters:
    ///   - faces: unit embeddings of every face in the photo.
    ///   - people: for each person, the unit embeddings of their sample faces.
    /// - Returns: `.any` gives the best similarity of any face to any person.
    ///   `.together` needs every person on a *different* face and gives the
    ///   weakest of those matches (best over all face assignments).
    ///   Returns -1 when there is nothing to compare.
    static func score(faces: [[Float]], people: [[[Float]]], mode: MatchMode) -> Float {
        let active = people.filter { !$0.isEmpty }
        guard !faces.isEmpty, !active.isEmpty else { return -1 }

        // best[p][f] = how well face f matches person p
        let best: [[Float]] = active.map { samples in
            faces.map { face in samples.reduce(-1) { max($0, dot(face, $1)) } }
        }

        if mode == .any || active.count == 1 {
            return best.map { $0.max() ?? -1 }.max() ?? -1
        }
        guard faces.count >= active.count else { return -1 }

        var used = [Bool](repeating: false, count: faces.count)
        var result: Float = -1
        func assign(_ p: Int, _ currentMin: Float) {
            if p == best.count { result = max(result, currentMin); return }
            for f in 0..<faces.count where !used[f] {
                let m = min(currentMin, best[p][f])
                if m <= result { continue }  // cannot beat the best found so far
                used[f] = true
                assign(p + 1, m)
                used[f] = false
            }
        }
        assign(0, .greatestFiniteMagnitude)
        return result
    }

    static func dot(_ a: [Float], _ b: [Float]) -> Float {
        var s: Float = 0
        vDSP_dotpr(a, 1, b, 1, &s, vDSP_Length(min(a.count, b.count)))
        return s
    }
}
