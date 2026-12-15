@testable import CorvusCore
import XCTest

final class TranscriptTests: XCTestCase {
    private func voiceNote(_ transcript: String?, language: String = "") -> Message {
        var m = Message()
        m.ts = 10
        m.authorKey = "u"
        var a = Attachment()
        a.id = "a1"
        a.contentType = "audio/aac"
        a.transcript = transcript
        a.transcriptLanguage = language
        m.attachments = [a]
        return m
    }

    func testTranscriptSurvivesTheHistoryRecords() {
        let done = Records.messageFromRecord(Records.message("u", voiceNote("Ahoj, zítra v Olomouci.", language: "cs")))
        XCTAssertEqual(done.attachments.first?.transcript, "Ahoj, zítra v Olomouci.")
        XCTAssertEqual(done.attachments.first?.transcriptLanguage, "cs")

        // No speech is a finished transcript too: it is not tried again.
        let silent = Records.messageFromRecord(Records.message("u", voiceNote("")))
        XCTAssertEqual(silent.attachments.first?.transcript, "")

        let untouched = Records.messageFromRecord(Records.message("u", voiceNote(nil)))
        XCTAssertNil(untouched.attachments.first?.transcript)

        var m = voiceNote(nil)
        Records.applyExtras(&m, jsonObject(Records.attachmentsUpdate("u", voiceNote("later", language: "en"))["d"]))
        XCTAssertEqual(m.attachments.first?.transcript, "later")
    }

    func testSearchFindsTranscripts() {
        let m = voiceNote("see you in Olomouc tomorrow")
        XCTAssertEqual(ChatSearch.matches([m], "olomouc"), [m.id])
        XCTAssertEqual(ChatSearch.matches([voiceNote(nil)], "olomouc"), [])
    }
}
