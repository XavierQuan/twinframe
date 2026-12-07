import Foundation

/// Why a link is uncertain, in plain words. Built from the pair's notes and the picture verdict
/// in `evidence_json`; plain string work, checked by the self-test.
struct ReviewExplanation: Equatable {
    /// One sentence: what speaks for the match and what speaks against it.
    var headline: String
    /// What that usually means.
    var detail: String
    /// What was measured, one line each, followed by the matcher's own notes.
    var points: [String]

    static func make(pair: PairRecord, nameA: String, nameB: String) -> ReviewExplanation {
        let notes = pair.notes.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        func noted(_ text: String) -> Bool { notes.contains { $0.localizedCaseInsensitiveContains(text) } }
        var headline: String
        var detail: String
        var covered: [String] = []

        if pair.visualOnly {
            if noted("sound differs") {
                headline = "The pictures match, but the sound is different."
                detail = "This can be the same video with another soundtrack, a dub or a commentary. It can also be two videos that only look alike."
                covered.append("the pictures match but the sound differs")
            } else {
                headline = "Matched by picture alone."
                detail = "At least one of the two files has no sound that could be compared, so only the pictures speak for this match."
                covered.append("matched by picture only")
            }
        } else {
            switch pair.picture {
            case "differ":
                headline = "The sound matches, but the pictures are different."
                detail = "The same sound can lie under different pictures: another cut, or a different video set to the same music."
                covered.append("the sound matches but the pictures differ")
            case "partial":
                headline = "The sound matches, but the pictures agree only in part."
                detail = "Some of the compared moments look alike and others do not. One file may show other footage for part of its length."
                covered.append("the sound matches, but the pictures agree at only")
                covered.append("the keyframes agree only in part")
            case "agree":
                headline = "Sound and pictures agree, but the evidence is thin."
                detail = "The stretch that matches is short, or the match is noisy, so the link stays below the level at which files are grouped."
            default:
                headline = "The sound matches, but no picture has confirmed it."
                detail = "Too few frames could be compared at the same moments to say whether the pictures agree."
                covered.append("no picture has been compared yet")
            }
        }

        var points: [String] = []
        if let matched = pair.audioMatched, matched > 0, !pair.visualOnly {
            var line = "\(Fmt.duration(matched)) of sound match"
            if let ber = pair.audioBER { line += ", with \(Fmt.percent(ber, digits: 1)) of the fingerprint bits differing (unrelated sound gives 50%)" }
            points.append(line + ".")
        }
        if let checked = pair.visualChecked, checked > 0, let agree = pair.visualAgree {
            points.append("\(Fmt.percent(agree)) of \(Fmt.count(checked)) compared keyframes look alike.")
        }
        if let moments = pair.exactMoments, moments > 0, let agree = pair.exactAgree {
            points.append("Decoded at the same \(moments) moments, the frames look alike at \(agree).")
        }
        switch pair.relation {
        case "a_in_b": points.append("If this is a match, \(nameA) is an excerpt of \(nameB).")
        case "b_in_a": points.append("If this is a match, \(nameB) is an excerpt of \(nameA).")
        case "overlap": points.append("If this is a match, the two files share only part of their content.")
        default: break
        }
        if pair.sampled { points.append("The files were compared at a few sample points only; a full read will compare the rest.") }
        if pair.mirrored { points.append("One picture is the mirror image of the other.") }
        // The matcher's notes, except those the headline already says.
        for note in notes where !covered.contains(where: { note.localizedCaseInsensitiveContains($0) }) {
            if note.localizedCaseInsensitiveContains("mirrored") && pair.mirrored { continue }
            points.append(note.capitalizedFirst + (note.hasSuffix(".") ? "" : "."))
        }
        return ReviewExplanation(headline: headline, detail: detail, points: points)
    }
}
