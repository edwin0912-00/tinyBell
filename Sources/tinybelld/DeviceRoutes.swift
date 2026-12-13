import Foundation
import TinyBellCore

/// The phone's HTTP routes. Everything except the static page needs the token.
extension DeviceDaemon {
    private static let staticTypes = ["index.html": "text/html; charset=utf-8",
                                      "app.js": "text/javascript; charset=utf-8",
                                      "style.css": "text/css; charset=utf-8"]
    private static let maxShotBytes = 16 * 1024 * 1024

    func route(_ req: HTTPRequest) -> HTTPResponse {
        switch (req.method, req.path) {
        case ("GET", "/family"):
            guard tokenMatches(req, token) else { return HTTPResponse(403) }
            return familyResponse(familySnapshot())
        case ("POST", "/family/cmd"):
            guard tokenMatches(req, token) else { return HTTPResponse(403) }
            guard let command = try? Command.decode(req.body) else { return HTTPResponse(400) }
            switch command {
            case .familyReceive, .familyDelivered:
                let reply = apply(command)
                var state = familySnapshot()
                state.familyAcceptedID = reply.familyAcceptedID
                state.familyError = reply.familyError
                return familyResponse(state)
            case .familySend, .familyRead, .familyDraft: return HTTPResponse(403)
            default: return HTTPResponse(400)
            }
        case ("GET", "/routine"):
            guard tokenMatches(req, token) else { return HTTPResponse(403) }
            let state = snapshot()
            return routineResponse(state, status: state.routine == nil ? 503 : 200)
        case ("POST", "/routine/cmd"):
            guard tokenMatches(req, token) else { return HTTPResponse(403) }
            guard req.body.count <= 32_768, let command = try? Command.decode(req.body) else { return HTTPResponse(400) }
            switch command {
            case .routineConfigure, .routineReleaseToday:
                let result = applyWithStatus(command)
                return routineResponse(result.state, status: result.status)
            default: return HTTPResponse(403)
            }
        case ("GET", "/assignment"):
            guard tokenMatches(req, token) else { return HTTPResponse(403) }
            let view = studyParentView()
            return studyResponse(view, error: snapshot().studyError, status: view == nil ? 503 : 200)
        case ("POST", "/assignment/cmd"):
            guard tokenMatches(req, token) else { return HTTPResponse(403) }
            guard req.body.count <= 32_768, let command = try? Command.decode(req.body) else { return HTTPResponse(400) }
            switch command {
            case .studySet, .studyReview, .studyClear:
                let result = applyWithStatus(command)
                return studyResponse(studyParentView(), error: result.state.studyError, status: result.status)
            default: return HTTPResponse(403)
            }
        case ("GET", "/state"):
            guard tokenMatches(req, token) else { return HTTPResponse(403) }
            return jsonResponse(apply(.status))
        case ("POST", "/cmd"):
            guard tokenMatches(req, token) else { return HTTPResponse(403) }
            guard let command = try? Command.decode(req.body) else { return HTTPResponse(400) }
            switch command {
            case .familySend, .familyReceive, .familyRead, .familyDraft, .familyDelivered,
                 .routineConfigure, .routineReleaseToday, .routineStart, .routineFinish, .routineScreenStatus,
                 .studySet, .studySubmit, .studyReview, .studyClear: return HTTPResponse(403)
            default: break
            }
            log("phone: \(command)")
            let result = apply(command)
            if result.policyError != nil {
                return HTTPResponse(503, "application/json", Data("{\"error\":\"policy-save-failed\"}".utf8))
            }
            return jsonResponse(result)
        case ("POST", "/voice"):
            guard tokenMatches(req, token) else { return HTTPResponse(403) }
            // The server already refused bodies over 2 MB with 413.
            guard !req.body.isEmpty else { return HTTPResponse(400) }
            guard storeVoice(req.body) != nil else { return HTTPResponse(500) }
            log("phone: voice note, \(req.body.count) bytes")
            return jsonResponse(snapshot())
        case ("GET", "/history"):
            guard tokenMatches(req, token) else { return HTTPResponse(403) }
            return historyResponse()
        case ("GET", "/shot"):
            guard tokenMatches(req, token) else { return HTTPResponse(403) }
            guard let picture = readRegularFile(shotPath, maxBytes: Self.maxShotBytes) else { return HTTPResponse(404) }
            return HTTPResponse(200, "image/jpeg", picture)
        case ("GET", _):
            let name = req.path == "/" ? "index.html" : String(req.path.dropFirst())
            guard let type = Self.staticTypes[name],
                  let body = FileManager.default.contents(atPath: "\(home)/phone/\(name)") else { return HTTPResponse(404) }
            return HTTPResponse(200, type, body)
        default:
            return HTTPResponse(404)
        }
    }

    private struct RoutineReply: Encodable {
        let routine: RoutineSnapshot?
        let routineError: String?
    }
    private func routineResponse(_ state: DeviceState, status: Int) -> HTTPResponse {
        let reply = RoutineReply(routine: state.routine, routineError: state.routineError)
        return HTTPResponse(status, "application/json", (try? JSONEncoder().encode(reply)) ?? Data())
    }

    private struct StudyReply: Encodable {
        let assignment: StudyParentView?
        let assignmentError: String?
    }
    private func studyResponse(_ view: StudyParentView?, error: String?, status: Int) -> HTTPResponse {
        let reply = StudyReply(assignment: view, assignmentError: error)
        return HTTPResponse(status, "application/json", (try? JSONEncoder().encode(reply)) ?? Data())
    }

    private func familyResponse(_ state: DeviceState) -> HTTPResponse {
        var state = state
        state.routine = nil; state.routineError = nil
        state.study = nil; state.studyError = nil
        return HTTPResponse(state.familyError == nil ? 200 : 503, "application/json", (try? JSONEncoder().encode(state)) ?? Data())
    }

    private func jsonResponse(_ state: DeviceState) -> HTTPResponse {
        var state = state
        state.familyAcceptedID = nil
        state.familyDrafts = nil
        state.familyMessages = nil
        state.familyError = nil
        state.routine = nil; state.routineError = nil
        state.study = nil; state.studyError = nil
        return HTTPResponse(200, "application/json", (try? JSONEncoder().encode(state)) ?? Data())
    }

    /// The disclosed history export: the logged-in user's browsers, last 7 days.
    /// Nobody at the screen (login window, setup assistant) means nothing to export.
    private func historyResponse() -> HTTPResponse {
        let user = consoleUser()
        let entries: [HistoryEntry] = (user.isEmpty || user == "root") ? [] : BrowserHistory.export(user: user, days: 7)
        return HTTPResponse(200, "application/json", (try? JSONEncoder().encode(entries)) ?? Data("[]".utf8))
    }

    /// Owner of /dev/console is the user at the screen.
    private func consoleUser() -> String {
        guard let result = DaemonTool.run("/usr/bin/stat", ["-f", "%Su", "/dev/console"], capture: true, timeout: 5),
              result.succeeded else { return "" }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
