import XCTest
@testable import TinyBellCore

final class RoutineRelayTests: XCTestCase {
    func testRoutineRoutesAlwaysRequireParentAuthorization() {
        func decide(_ path: String, _ method: String, token: String? = nil) -> RelayRules.APIDecision {
            var headers = ["content-length":"0"]
            if let token = token { headers["x-tinybell-token"] = token }
            return RelayRules.apiDecision(.init(method: method, target: path, version: "HTTP/1.1", headers: headers), relayToken: "fixture-parent-token", daemonConfigured: true, noKey: true)
        }
        XCTAssertEqual(decide("/api/routine", "GET"), .reject(status: 403, error: "forbidden"))
        XCTAssertEqual(decide("/api/routine/cmd", "POST"), .reject(status: 403, error: "forbidden"))
        XCTAssertEqual(decide("/api/routine", "GET", token: "fixture-parent-token"), .forward(.routine, bodyLength: 0))
        XCTAssertEqual(decide("/api/routine/cmd", "POST", token: "fixture-parent-token"), .forward(.routineCommand, bodyLength: 0))
    }
    func testParentCommandsAreNotAcceptedByLegacyPathAndSelfReportIsLocal() throws {
        let configure = Array(try Command.routineConfigure(plan: .starter, expectedRevision: 0).encode())
        let release = Array(try Command.routineReleaseToday(true).encode())
        let start = Array(try Command.routineStart("morning/am-water").encode())
        XCTAssertEqual(RelayRules.apiPayloadDecision(route:.routineCommand,body:configure),.accept)
        XCTAssertEqual(RelayRules.apiPayloadDecision(route:.routineCommand,body:release),.accept)
        XCTAssertEqual(RelayRules.apiPayloadDecision(route:.command,body:configure),.reject(status:403,error:"private-route-required"))
        XCTAssertEqual(RelayRules.apiPayloadDecision(route:.routineCommand,body:start),.reject(status:400,error:"parent-routine-command-required"))
        XCTAssertEqual(RelayRules.apiPayloadDecision(route:.command,body:start),.reject(status:403,error:"private-route-required"))
    }
    func testLegacySnapshotsKeepRoutinePrivate() throws {
        let data = Array(#"{"online":true,"routine":{"note":"fixture"},"routineError":"fixture","locked":false}"#.utf8)
        let answer = RelayRules.apiAnswer(route: .state, upstreamStatus: 200, body: data)
        let result = try JSONSerialization.jsonObject(with: Data(answer.body)) as? [String: Any]
        XCTAssertNil(result?["routine"]); XCTAssertNil(result?["routineError"]); XCTAssertEqual(result?["online"] as? Bool, true)
    }
}
