import Foundation
import Testing
@testable import QuillCore

@Test func wordsSkipMarkdownPunctuation() {
    #expect(wordCount("# Pitch\n\n- [ ] call **Sam** today — don't wait") == 6)
    #expect(wordCount("") == 0)
    #expect(wordCount("  ---  ") == 0)
}
