import Testing
@testable import QuillCore

@Test func aReplySplitsIntoHeadingsListsCodeAndTables() {
    let reply = """
    ## Plan
    Two paths.
    Pick one.

    - ship the beta
      and tell Sam
      - nested
    2. then measure
    - [x] done

    ```swift
    let a = 1

    let b = "| not | a table |"
    ```

    | Path | Cost |
    |:--|--:|
    | A | low \\| fine |
    | B |

    > careful
    > now

    ---
    """
    #expect(markdownBlocks(reply) == [
        .heading(2, "Plan"),
        .paragraph("Two paths.\nPick one."),
        .item(depth: 0, marker: "•", text: "ship the beta and tell Sam"),
        .item(depth: 1, marker: "•", text: "nested"),
        .item(depth: 0, marker: "2.", text: "then measure"),
        .item(depth: 0, marker: "☑", text: "done"),
        .code(language: "swift", text: "let a = 1\n\nlet b = \"| not | a table |\""),
        .table(header: ["Path", "Cost"], rows: [["A", "low | fine"], ["B", ""]]),
        .quote("careful\nnow"),
        .rule,
    ])
}

@Test func aFenceStillStreamingStaysCode() {
    #expect(markdownBlocks("Look:\n```ts\nconst a = 1\n# not a heading") == [.paragraph("Look:"), .code(language: "ts", text: "const a = 1\n# not a heading")])
}

@Test func onlyTheNotesBlockLeavesABrainstormReply() {
    #expect(withoutNotes("## Idea\n\nUse `<div>` and **bold**.\n<notes>[{\"quote\": \"a\"}]</notes>") == "## Idea\n\nUse `<div>` and **bold**.")
    #expect(withoutNotes("Thinking.\n<notes>[{\"qu") == "Thinking.")
    #expect(withoutNotes("Thinking.\n<not") == "Thinking.")
}
