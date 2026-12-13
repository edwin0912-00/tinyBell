import XCTest
@testable import TinyBellCore

final class FamilyRelayTests: XCTestCase {
    private let relayToken = "relay-family-secret"

    private func decide(_ method: String, _ target: String, token: String? = nil,
                        noKey: Bool = false, configured: Bool = true,
                        headers: [String: String] = [:]) -> RelayRules.APIDecision {
        var requestHeaders = headers
        if let token = token { requestHeaders["x-tinybell-token"] = token }
        let head = RelayRules.HTTPHead(method: method, target: target, version: "HTTP/1.1", headers: requestHeaders)
        return RelayRules.apiDecision(head, relayToken: relayToken, daemonConfigured: configured, noKey: noKey)
    }

    func testPrivateFamilyRoutesMapToTheDaemonRoutes() {
        XCTAssertEqual(decide("GET", "/api/family", token: relayToken), .forward(.family, bodyLength: 0))
        XCTAssertEqual(decide("GET", "/api/family?after=10", token: relayToken), .forward(.family, bodyLength: 0))
        XCTAssertEqual(decide("POST", "/api/family/cmd", token: relayToken, headers: ["content-length": "37"]),
                       .forward(.familyCommand, bodyLength: 37))

        XCTAssertEqual(RelayRules.APIRoute.family.method, "GET")
        XCTAssertEqual(RelayRules.APIRoute.family.upstreamPath, "/family")
        XCTAssertEqual(RelayRules.APIRoute.familyCommand.method, "POST")
        XCTAssertEqual(RelayRules.APIRoute.familyCommand.upstreamPath, "/family/cmd")
        XCTAssertEqual(RelayRules.upstreamContentType(route: .familyCommand, phoneValue: nil), "application/json")
    }

    func testNoKeyBypassAppliesToLegacyControlsButNeverFamilyRoutes() {
        XCTAssertEqual(decide("GET", "/api/state", noKey: true), .forward(.state, bodyLength: 0))
        XCTAssertEqual(decide("POST", "/api/cmd", noKey: true, headers: ["content-length": "0"]),
                       .forward(.command, bodyLength: 0))

        let privateRequests = [
            ("GET", "/api/family"),
            ("POST", "/api/family/cmd"),
            ("GET", "/api/family/unknown"),
        ]
        for (method, path) in privateRequests {
            XCTAssertEqual(decide(method, path), .reject(status: 403, error: "forbidden"), path)
            XCTAssertEqual(decide(method, path, noKey: true), .reject(status: 403, error: "forbidden"), path)
            XCTAssertEqual(decide(method, path, token: "wrong", noKey: true), .reject(status: 403, error: "forbidden"), path)
        }
        XCTAssertEqual(decide("GET", "/api/family", token: relayToken, noKey: true), .forward(.family, bodyLength: 0))
        XCTAssertEqual(decide("POST", "/api/family/cmd", token: relayToken, noKey: true,
                              headers: ["content-length": "0"]),
                       .forward(.familyCommand, bodyLength: 0))

        let emptyToken = RelayRules.HTTPHead(method: "GET", target: "/api/family", version: "HTTP/1.1",
                                             headers: ["x-tinybell-token": ""])
        XCTAssertEqual(RelayRules.apiDecision(emptyToken, relayToken: "", daemonConfigured: true, noKey: true),
                       .reject(status: 403, error: "forbidden"), "no-key cannot turn an empty relay token into a private credential")
    }

    func testPrivateCommandsCannotUseGenericCmdAndPrivateRouteRejectsOtherCommands() {
        let familyCases = ["familySend", "familyReceive", "familyRead", "familyDelivered", "familyDraft"]
        for name in familyCases {
            let body = Array("{\"\(name)\":{\"id\":\"m1\"}}".utf8)
            XCTAssertTrue(RelayRules.isFamilyCommandBody(body), name)
            XCTAssertEqual(RelayRules.apiPayloadDecision(route: .command, body: body),
                           .reject(status: 403, error: "private-route-required"), name)
            XCTAssertEqual(RelayRules.apiPayloadDecision(route: .familyCommand, body: body), .accept, name)
        }

        let ordinary = Array(#"{"ring":{}}"#.utf8)
        XCTAssertEqual(RelayRules.apiPayloadDecision(route: .command, body: ordinary), .accept)
        XCTAssertEqual(RelayRules.apiPayloadDecision(route: .familyCommand, body: ordinary),
                       .reject(status: 400, error: "family-command-required"))
        for invalid in [Array("".utf8), Array("not-json".utf8), Array(#"{"ring":{},"familySend":{}}"#.utf8),
                        Array(#"{"familySend":{},"familyRead":{}}"#.utf8)] {
            XCTAssertFalse(RelayRules.isFamilyCommandBody(invalid))
            XCTAssertEqual(RelayRules.apiPayloadDecision(route: .familyCommand, body: invalid),
                           .reject(status: 400, error: "family-command-required"))
        }
        XCTAssertTrue(RelayRules.containsFamilyCommand(Array(#"{"familySend":{},"ring":{}}"#.utf8)),
                      "a mixed payload must not bypass the legacy route guard")
    }

    func testLegacyStateAndCommandResponsesStripFamilyFieldsRecursively() throws {
        let state = Array(#"{"locked":true,"familyMessages":[{"text":"private"}],"familyError":"private","familyDrafts":{"parent1":"draft"},"nested":{"familyMessages":["also private"],"ok":1}}"#.utf8)
        for route in [RelayRules.APIRoute.state, .command] {
            let answer = RelayRules.apiAnswer(route: route, upstreamStatus: 200, body: state)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(answer.body)) as? [String: Any])
            XCTAssertEqual(json["locked"] as? Bool, true)
            XCTAssertNil(json["familyMessages"])
            XCTAssertNil(json["familyError"])
            XCTAssertNil(json["familyDrafts"])
            let nested = try XCTUnwrap(json["nested"] as? [String: Any])
            XCTAssertNil(nested["familyMessages"])
            XCTAssertEqual(nested["ok"] as? Int, 1)
        }

        XCTAssertEqual(RelayRules.apiAnswer(route: .family, upstreamStatus: 200, body: state).body, state,
                       "the authenticated family route may return its inbox fields")
        let ordinary = Array(#"{"locked":true}"#.utf8)
        XCTAssertEqual(RelayRules.apiAnswer(route: .state, upstreamStatus: 200, body: ordinary).body, ordinary,
                       "ordinary legacy responses keep their bytes unchanged")
    }
}
