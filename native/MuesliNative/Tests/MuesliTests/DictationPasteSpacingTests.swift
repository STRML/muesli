import AppKit
import Testing
@testable import MuesliNativeApp

@Suite("Dictation paste spacing")
@MainActor
struct DictationPasteSpacingTests {
    @Test("successive dictations are separated without changing their raw text")
    func successiveDictations() async {
        let chunks = [
            "Okay, transcribing whether this adds a space after the punctuation or not.",
            "So that we can start immediately.",
            "Yeah, it is not seeming to add any punctuation after the full stop.",
        ]
        var inserted = ""
        for text in chunks {
            inserted += await paste(text, dictation: true)
        }
        #expect(inserted == chunks.joined(separator: " ") + " ")
        #expect(chunks.allSatisfy { $0.last == "." })
    }

    @Test("normal paste remains verbatim")
    func verbatimPaste() async {
        #expect(await paste("Quill output.", dictation: false) == "Quill output.")
    }

    @Test("dictation does not double existing spacing or pad CJK", arguments: ["Done. ", "Done.\n", "结束。", "終わり。"])
    func preserveFormatting(text: String) async {
        #expect(await paste(text, dictation: true) == text)
    }

    @Test("dictation adds a leading space only after a word character in the target field", arguments: [
        ("o", "hello", " hello"), (".", "Next one", " Next one"), ("!", "Yes", " Yes"),
        (" ", "hello", "hello"), ("\n", "hello", "hello"), ("\t", "hello", "hello"),
        ("(", "hello", "hello"), ("[", "hello", "hello"), ("/", "path", "path"),
        ("o", ", and more", ", and more"), ("o", ". Done", ". Done"),
        ("字", "你好", "你好"), ("o", "你好", "你好"), ("字", "hello", "hello"),
        ("\"", "hello", "hello"), ("'", "hello", "hello"), ("`", "code", "code"), ("*", "bold", "bold"),
    ] as [(Character, String, String)])
    func leadingSpace(fixture: (Character, String, String)) async {
        #expect(await paste(fixture.1, dictation: true, preceding: fixture.0) == fixture.2)
    }

    @Test("no readable cursor context leaves the start of the text alone")
    func noContext() async {
        #expect(await paste("hello", dictation: true, preceding: nil) == "hello")
    }

    @Test("verbatim paste never reads or applies cursor spacing")
    func verbatimIgnoresContext() async {
        #expect(await paste("Quill output.", dictation: false, preceding: "o") == "Quill output.")
    }

    @Test("leading and trailing spacing combine for a sentence pasted mid-line")
    func bothSides() async {
        #expect(await paste("It works.", dictation: true, preceding: "o") == " It works. ")
    }

    /// A private pasteboard and injected dispatcher exercise production staging
    /// and restoration without sending keystrokes or touching the real clipboard.
    private func paste(_ text: String, dictation: Bool, preceding: Character? = nil) async -> String {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("muesli-spacing-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("original clipboard", forType: .string)
        var delivered = ""
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            PasteController.paste(
                text: text,
                appendDictationSentenceSpace: dictation,
                precedingCharacterProvider: { _ in preceding },
                pasteboard: pasteboard,
                targetApplicationProvider: { nil },
                simulatePasteAction: { _ in
                    delivered = pasteboard.string(forType: .string) ?? ""
                    return true
                },
                onClipboardSettled: { continuation.resume() }
            )
        }
        #expect(pasteboard.string(forType: .string) == "original clipboard")
        return delivered
    }
}
