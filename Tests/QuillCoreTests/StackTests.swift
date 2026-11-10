import Foundation
import Testing
@testable import QuillCore

let brainstorm = """
# Hackathon ideas

- AR study buddy
  - Pros: works offline
  - Cons:
-
-
"""

@Test func twoModelsFillingTheSameBlanksBothLand() {
    let claude = brainstorm.replacingOccurrences(of: "-\n-", with: "- Voice-first lecture notes\n  - Pros: hands-free\n  - Cons: noisy rooms\n-")
    let codex = brainstorm.replacingOccurrences(of: "-\n-", with: "- Peer-review marketplace\n  - Pros: network effects\n  - Cons: cold start\n-")
    let out = stack(base: brainstorm, versions: [claude, codex]).text
    #expect(out.contains("- Voice-first lecture notes"))
    #expect(out.contains("- Peer-review marketplace"))
    #expect(out.contains("- AR study buddy\n  - Pros: works offline"))
    #expect(out.range(of: "Voice-first")!.lowerBound < out.range(of: "Peer-review")!.lowerBound)
}

@Test func filledLabelsStackUnderTheWritersEntry() {
    let a = brainstorm.replacingOccurrences(of: "  - Cons:\n", with: "  - Cons: needs a camera\n")
    let b = brainstorm.replacingOccurrences(of: "  - Cons:\n", with: "  - Cons: battery drain\n")
    let out = stack(base: brainstorm, versions: [a, b]).text
    #expect(out.contains("  - Cons: needs a camera\n  - Cons: battery drain\n"))
}

@Test func conflictingRewritesOfTheWritersTextShowThePrimaryAndKeepTheOther() {
    let a = brainstorm.replacingOccurrences(of: "AR study buddy", with: "AR tutor")
    let b = brainstorm.replacingOccurrences(of: "AR study buddy", with: "Study buddy in AR")
    let (out, forks) = stack(base: brainstorm, versions: [a, b])
    #expect(out.contains("- AR tutor\n"))
    #expect(!out.contains("Study buddy in AR"))
    let found = spans(forks, in: out, names: ["Claude Code", "Codex"])
    #expect(found.count == 1)
    #expect((out as NSString).substring(with: found[0].range) == "AR tutor")
    #expect(found[0].versions == [Version(by: "Claude Code", text: "AR tutor"), Version(by: "Codex", text: "Study buddy in AR")])
}

@Test func threeRewritesOfOneSentenceAreThreeVersions() {
    let base = "# Pitch\n\nWe are basically building a tool.\n\nWriters lose hours.\n"
    let rewrites = ["We build a tool.", "We are building a tool.", "We make a tool for writers."]
    let (out, forks) = stack(base: base, versions: rewrites.map { base.replacingOccurrences(of: "We are basically building a tool.", with: $0) })
    let found = spans(forks, in: out, names: ["Claude Code", "Codex", "Cursor"])
    #expect(found.count == 1)
    #expect(found[0].versions.map(\.by) == ["Claude Code", "Codex", "Cursor"])
    let shown = (out as NSString).substring(with: found[0].range)
    #expect(shown == found[0].versions[0].text)
    #expect(out.replacingOccurrences(of: shown, with: found[0].versions[2].text).contains("We make a tool for writers."))
}

@Test func theSameRewriteFromTwoModelsIsOneVersionCreditedToBoth() {
    let a = brainstorm.replacingOccurrences(of: "AR study buddy", with: "AR tutor")
    let (out, forks) = stack(base: brainstorm, versions: [a, a])
    #expect(out == a)
    let found = spans(forks, in: out, names: ["Claude Code", "Codex"])
    #expect(found.map(\.versions) == [[Version(by: "Claude Code and Codex", text: "tutor")]])
}

@Test func separateEditsFromEachModelAllApply() {
    let a = brainstorm.replacingOccurrences(of: "# Hackathon ideas", with: "# Hackathon ideas for Luma")
    let b = brainstorm + "\n\n## Next step\nPick one by Friday."
    let out = stack(base: brainstorm, versions: [a, b]).text
    #expect(out.hasPrefix("# Hackathon ideas for Luma"))
    #expect(out.hasSuffix("Pick one by Friday."))
}

@Test func identicalFillsAreNotRepeated() {
    let a = brainstorm.replacingOccurrences(of: "  - Cons:\n", with: "  - Cons: battery drain\n")
    #expect(stack(base: brainstorm, versions: [a, a]).text == a)
}


@Test func fillsUnderTheWritersItemStayUnderIt() {
    let base = "## Ideas\n\n- Quiz at check-in\n  - Pros:\n  - Cons:\n-\n  - Pros:\n  - Cons:\n"
    let claude = "## Ideas\n\n- Quiz at check-in\n  - Pros: easy opener\n  - Cons: slows check-in\n- Blotter swap\n  - Pros: meet people\n  - Cons: put on the spot\n"
    let codex = "## Ideas\n\n- Quiz at check-in\n  - Pros: helps beginners\n  - Cons: narrows choices\n- Before and after blend\n  - Pros: shows one change\n  - Cons: needs prep\n"
    let out = stack(base: base, versions: [claude, codex]).text
    #expect(out == "## Ideas\n\n- Quiz at check-in\n  - Pros: easy opener\n  - Pros: helps beginners\n  - Cons: slows check-in\n  - Cons: narrows choices\n- Blotter swap\n  - Pros: meet people\n  - Cons: put on the spot\n- Before and after blend\n  - Pros: shows one change\n  - Cons: needs prep\n")
}
