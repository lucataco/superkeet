import XCTest
@testable import Superkeet

final class EngineReplyTests: XCTestCase {
    func testAcknowledgementDecodes() throws {
        let reply = try XCTUnwrap(EngineReply(decoding: #"{"status":"ok","state":"recording","session_id":"abc","protocol_version":2}"#))
        XCTAssertTrue(reply.isOK)
        XCTAssertEqual(reply.state, "recording")
        XCTAssertEqual(reply.sessionID, "abc")
        XCTAssertEqual(reply.protocolVersion, 2)
        XCTAssertNil(reply.rejection)
    }

    func testVocabularySupportIsReadFromTheFeatureList() throws {
        let older = try XCTUnwrap(EngineReply(decoding: #"{"status":"ok","state":"idle","protocol_version":2}"#))
        XCTAssertFalse(older.favoursVocabulary)
        let newer = try XCTUnwrap(EngineReply(decoding:
            #"{"status":"ok","state":"idle","protocol_version":2,"features":["vocabulary","early_start"]}"#))
        XCTAssertTrue(newer.favoursVocabulary)
        let other = try XCTUnwrap(EngineReply(decoding: #"{"status":"ok","state":"idle","features":[]}"#))
        XCTAssertFalse(other.favoursVocabulary)
    }

    func testErrorReplyCarriesTheEngineReason() throws {
        let reply = try XCTUnwrap(EngineReply(decoding:
            #"{"status":"error","message":"Could not start audio capture: Input device 'USB Mic' not found","protocol_version":2}"#))
        XCTAssertFalse(reply.isOK)
        XCTAssertEqual(reply.rejection, "Could not start audio capture: Input device 'USB Mic' not found")
    }

    func testErrorReplyWithoutMessageStillCountsAsRefusal() throws {
        let reply = try XCTUnwrap(EngineReply(decoding: #"{"status":"error","message":"  "}"#))
        XCTAssertEqual(reply.rejection, "Dictation couldn't handle that request.")
        XCTAssertEqual(EngineReply(decoding: #"{"status":"error"}"#)?.rejection, "Dictation couldn't handle that request.")
    }

    func testMissingOrGarbledReplyMeansNoAnswer() {
        XCTAssertNil(EngineReply(decoding: nil))
        XCTAssertNil(EngineReply(decoding: ""))
        XCTAssertNil(EngineReply(decoding: "not json"))
        XCTAssertNil(EngineReply(decoding: #"{"state":"idle"}"#))
    }
}
