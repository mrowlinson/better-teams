// ApprovalGraph.swift — approvals lane: Graph beta Approvals app API
// client. One funnel (`execute`) so the allowlist sees a single call
// site. Tests inject a stub transport; production uses URLSession with
// the profile's Graph token. 401/403 fails closed with the consent
// message (the app token lacks ApprovalSolution.ReadWrite; the trial
// probe 11-19 returned 401 "required scope(s) or role(s) not present").
// Blocking: call off the main thread (same contract as `CoreReads`).
import Foundation
import os

/// One sync Graph request (tests inject stubs; zero live network).
protocol ApprovalHTTP: Sendable {
    func send(_ method: String, url: URL, headers: [String: String], body: Data?) throws -> ApprovalHTTPResponse
}

struct ApprovalHTTPResponse: Sendable {
    var status: Int
    var data: Data
}

/// URLSession-backed sync request (semaphore bridge; production use).
/// Own ephemeral session (never .shared): no ambient cookies or credential
/// storage with the Graph Bearer, and redirects revalidate (P2-B02).
struct URLSessionApprovalHTTP: ApprovalHTTP {
    private let session: URLSession = URLSession(
        configuration: CredentialedSession.configuration(),
        delegate: CredentialedRedirectDelegate(services: [.graph]),
        delegateQueue: nil)

    func send(_ method: String, url: URL, headers: [String: String], body: Data?) throws -> ApprovalHTTPResponse {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.httpBody = body
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let request = req
        let session = self.session
        return try SyncBridge.run {
            let (data, resp) = try await session.data(for: request)
            return ApprovalHTTPResponse(status: (resp as? HTTPURLResponse)?.statusCode ?? 0, data: data)
        }
    }
}

/// One approvals operation (method + path + body in one place).
public enum ApprovalOperation: Sendable {
    /// `GET /solutions/approval/approvalItems` (received + sent).
    case list
    /// `GET /solutions/approval/approvalItems/{id}`.
    case get(String)
    /// `GET /solutions/approval/approvalItems/{id}/responses`.
    case responses(String)
    /// `POST .../{id}/responses` (approve or reject + optional comment).
    case respond(id: String, response: String, comments: String?)
    /// `POST .../{id}/cancel` (owner only; the service enforces it).
    case cancel(String)
}

public struct ApprovalGraph: Sendable {
    /// Beta base (the Approvals app API is beta-only). Spelled here so
    /// call sites never carry the host (allowlist lint).
    static let betaBase = "https://graph.microsoft.com/beta"
    static let itemsPath = "/solutions/approval/approvalItems"
    /// Decoder for Graph DateTimeOffset fields. Graph returns both
    /// `2026-11-10T15:20:00Z` and fractional `...:00.123Z`; the stock
    /// `.iso8601` strategy rejects the latter, so try fractional first.
    public static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { dec in
            let s = try dec.singleValueContainer().decode(String.self)
            if let date = Self.isoFractional.date(from: s) ?? Self.isoPlain.date(from: s) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: try dec.singleValueContainer(),
                debugDescription: "not an ISO8601 date: \(s)")
        }
        return d
    }

    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    var http: any ApprovalHTTP
    var token: @Sendable () throws -> String

    init(http: any ApprovalHTTP, token: @escaping @Sendable () throws -> String) {
        self.http = http
        self.token = token
    }

    /// Signed-in profile, URLSession transport. The profile is captured
    /// at creation so the client stays bound to one account; callers
    /// rebuild per account session (the store resets on switch).
    public static func production() -> ApprovalGraph {
        let profile = CoreLocal.activeProfileID()
        return ApprovalGraph(http: URLSessionApprovalHTTP()) {
            try CoreReads.graphToken(
                profile: profile, code: "approvals", ctx: CoreReads.production())
        }
    }

    // MARK: transport

    static func encode(_ id: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        return id.addingPercentEncoding(withAllowedCharacters: allowed) ?? id
    }

    /// Graph `error.message` (or code) of a failed call.
    static func graphError(_ data: Data) -> String {
        graphInner(data)?.message ?? graphInner(data)?.code ?? "request failed"
    }

    /// Graph `error.code` of a failed call (nil when absent/unparseable).
    static func graphCode(_ data: Data) -> String? {
        graphInner(data)?.code
    }

    private struct GraphInner: Decodable {
        let code: String?
        let message: String?
    }

    private struct GraphEnvelope: Decodable {
        let error: GraphInner?
    }

    private static func graphInner(_ data: Data) -> GraphInner? {
        (try? JSONDecoder().decode(GraphEnvelope.self, from: data))?.error
    }

    /// Split an auth failure into expired sign-in vs missing consent vs
    /// role/permission. A 401 alone cannot decide: the trial probe saw
    /// 401 for a missing scope, while an expired token also returns 401
    /// (`InvalidAuthenticationToken`).
    static func authFailure(status: Int, data: Data) -> String {
        let code = graphCode(data) ?? ""
        let message = (try? JSONDecoder().decode(GraphEnvelope.self, from: data))?.error?.message ?? ""
        let expired = code == "InvalidAuthenticationToken"
            || message.localizedCaseInsensitiveContains("expired")
            || message.localizedCaseInsensitiveContains("lifetime")
        if status == 401, expired {
            return "approvals: the sign-in expired — sign in again, then retry."
        }
        if status == 403, code == "Authorization_RequestDenied" {
            return "approvals: the account lacks permission for approvals — an admin must grant the role, then retry."
        }
        return "approvals: the sign-in lacks ApprovalSolution.ReadWrite — ask the owner for admin consent, then retry."
    }

    /// Run one approvals operation; non-2xx throws a user-facing error
    /// (no URL, no body echo of tokens). 401/403 means the token lacks
    /// `ApprovalSolution.ReadWrite`: fail closed with the consent story,
    /// never a bare status code. Every case calls `request` with a
    /// literal method so the allowlist lint sees this one call site.
    @discardableResult
    public func execute(_ op: ApprovalOperation) throws -> Data {
        switch op {
        case .list:
            return try requestPaged("GET", Self.itemsPath + "?$top=50&$orderby=createdDateTime desc")
        case .get(let id):
            return try request("GET", Self.itemsPath + "/" + Self.encode(id), json: nil)
        case .responses(let id):
            return try requestPaged("GET", Self.itemsPath + "/" + Self.encode(id) + "/responses?$top=100")
        case .respond(let id, let response, let comments):
            var body: [String: Any] = ["response": response]
            if let comments, !comments.isEmpty { body["comments"] = comments }
            return try request("POST", Self.itemsPath + "/" + Self.encode(id) + "/responses", json: body)
        case .cancel(let id):
            return try request("POST", Self.itemsPath + "/" + Self.encode(id) + "/cancel", json: nil)
        }
    }

    /// One request; non-2xx throws a user-facing error (no URL, no body
    /// echo of tokens).
    @discardableResult
    private func request(_ method: String, _ path: String, json: [String: Any]?) throws -> Data {
        let full = Self.betaBase + path
        guard let url = URL(string: full), url.host == "graph.microsoft.com" else {
            throw CoreCallError.failed("approvals: bad Graph path")
        }
        var headers = ["Authorization": "Bearer \(try token())"]
        var body: Data?
        if let json {
            body = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
            headers["Content-Type"] = "application/json"
        }
        return try perform(method, url: url, headers: headers, body: body)
    }

    /// Send one gated URL and map the status (401/403 split, no token echo).
    private func perform(
        _ method: String, url: URL, headers: [String: String], body: Data?
    ) throws -> Data {
        let resp: ApprovalHTTPResponse
        do {
            resp = try http.send(method, url: url, headers: headers, body: body)
        } catch {
            throw CoreCallError.failed("approvals: \(method) failed: \(error.localizedDescription)")
        }
        if resp.status == 401 || resp.status == 403 {
            throw CoreCallError.failed(Self.authFailure(status: resp.status, data: resp.data))
        }
        guard (200 ... 299).contains(resp.status) else {
            throw CoreCallError.failed("approvals: HTTP \(resp.status) (\(Self.graphError(resp.data)))")
        }
        return resp.data
    }

    /// Collection GET with `@odata.nextLink` following. Next links are
    /// absolute server-issued URLs: re-gate every one (HTTPS, Graph host
    /// only) and bound the walk so a looping server cannot page forever.
    /// Malformed pages throw instead of decoding as empty.
    private func requestPaged(_ method: String, _ path: String) throws -> Data {
        let full = Self.betaBase + path
        guard let first = URL(string: full), first.host == "graph.microsoft.com" else {
            throw CoreCallError.failed("approvals: bad Graph path")
        }
        let headers = ["Authorization": "Bearer \(try token())"]
        var url: URL? = first
        var values: [Any] = []
        var pages = 0
        while let pageURL = url {
            pages += 1
            guard pages <= 20 else {
                throw CoreCallError.failed("approvals: too many result pages")
            }
            let data = try perform(method, url: pageURL, headers: headers, body: nil)
            let obj: Any
            do {
                obj = try JSONSerialization.jsonObject(with: data)
            } catch {
                throw CoreCallError.failed("approvals: unreadable result page")
            }
            guard let dict = obj as? [String: Any], let value = dict["value"] as? [Any] else {
                throw CoreCallError.failed("approvals: unexpected result shape")
            }
            values += value
            if let next = dict["@odata.nextLink"] as? String, !next.isEmpty {
                do {
                    url = try CredentialedOrigin.validated(next, for: .graph)
                } catch {
                    throw CoreCallError.failed("approvals: refusing unsafe result page")
                }
            } else {
                url = nil
            }
        }
        return try JSONSerialization.data(withJSONObject: ["value": values])
    }
}
