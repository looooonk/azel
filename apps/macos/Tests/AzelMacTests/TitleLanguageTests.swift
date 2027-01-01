import XCTest
@testable import AzelMac

@MainActor
final class TitleLanguageTests: XCTestCase {
    func testFirstMessageControlsTheTitleLanguage() {
        let english = TitleLanguage("Follow `AGENTS.md`. Pursue a resolution to the reconstruction conjecture. Aim high.")
        XCTAssertEqual(english.languageCode, "eng")
        XCTAssertTrue(english.prompt(attempt: 0).contains("in English"))
        XCTAssertTrue(english.scriptMismatch("攻克重构猜想的关键缺口"))
        XCTAssertFalse(english.scriptMismatch("Attack the Reconstruction Conjecture"))
        XCTAssertFalse(english.scriptMismatch("Reconstruction de graphes"))
        let ambiguous = TitleLanguage("API")
        XCTAssertEqual(ambiguous.languageCode, "und")
        XCTAssertFalse(ambiguous.scriptMismatch("再構成予想"))
    }

    func testMixedScriptsAndTechnicalTerms() {
        let japanese = TitleLanguage("グラフの再構成予想について、これまでに分かっていることを教えてください。")
        XCTAssertEqual(japanese.languageCode, "jpn")
        XCTAssertFalse(japanese.scriptMismatch("再構成予想"))
        XCTAssertFalse(japanese.scriptMismatch("グラフの再構成"))
        XCTAssertTrue(japanese.scriptMismatch("Reconstructing graphs"))
        let korean = TitleLanguage("GitHub OAuth 인증이 계속 실패하는 원인을 찾아서 해결해 주세요.")
        XCTAssertEqual(korean.languageCode, "kor")
        XCTAssertFalse(korean.scriptMismatch("GitHub OAuth"))
        XCTAssertFalse(korean.scriptMismatch("GitHub 인증"))
        XCTAssertTrue(korean.scriptMismatch("GitHub login loop"))
        let chinese = TitleLanguage("请检查登录页面为何不断重定向并解决这个问题。")
        XCTAssertEqual(chinese.languageCode, "zho")
        XCTAssertFalse(chinese.scriptMismatch("登录页面重定向"))
    }

    func testRetryUsesFreshEventsAndNeverSavesASecondMismatch() async throws {
        let fixture = #"""
        import json, sys
        for line in sys.stdin:
            req = json.loads(line)
            params = req['params']
            thread = params['threadId']
            prompt = params['input'][0]['text']
            retry = 'native script' in prompt
            text = 'Reconstructing graphs' if retry and thread == 'corrected' else '攻克重构猜想的关键缺口'
            turn = {'id': str(req['id']), 'status': 'completed'}
            item = {'type': 'agentMessage', 'text': json.dumps({'title': text})}
            print(json.dumps({'method': 'item/completed', 'params': {'threadId': thread, 'turnId': turn['id'], 'item': item}}))
            print(json.dumps({'method': 'turn/completed', 'params': {'threadId': thread, 'turn': turn}}))
            print(json.dumps({'id': req['id'], 'result': {'turn': turn}}), flush=True)
        """#
        let store = DesktopStore()
        let peer = RuntimePeer(harness: .codex, executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-u", "-c", fixture])
        peer.onMessage = { event, _ in store.receive(event, from: .codex) }
        try peer.launch()
        defer { peer.shutdown() }
        let source = TitleLanguage("Please identify the main gap in the proof of the reconstruction conjecture.")
        for id in ["corrected", "mismatch"] {
            let title = try await store.suggestCodexTitle(source, target: "real", peer: peer, id: id, luna: true)
            XCTAssertEqual(title, id == "corrected" ? "Reconstructing graphs" : nil)
        }
    }
}
