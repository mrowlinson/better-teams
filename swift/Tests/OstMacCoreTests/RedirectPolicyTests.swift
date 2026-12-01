// RedirectPolicyTests.swift — msg-p01 P2-B02: redirects protect the
// request, not just a header list.
//
// Grants and authenticated writes never follow a cross-origin redirect;
// reads follow one only to an explicit service-valid target, on a fresh
// credential-free request. Token and upload sessions carry no ambient
// cookies or credential storage. Pure decision function + session config;
// zero network.
import XCTest

@testable import OstMacCore

final class RedirectPolicyTests: XCTestCase {
    static let graphFrom = URL(string: "https://graph.microsoft.com/v1.0/me")!
    static let chatFrom = URL(
        string: "https://amer.ng.msg.teams.microsoft.com/v1/users/ME/conversations")!
    static let tokenFrom = URL(
        string: "https://login.microsoftonline.com/common/oauth2/v2.0/token")!

    static let credentialedHeaders = [
        "Authorization": "Bearer FIXTURE",
        "Authentication": "skypetoken=FIXTURE-SKYPE",
        "X-SkypeToken": "FIXTURE",
        "Cookie": "s=1",
    ]

    static let plainHeaders = [
        "Content-Type": "application/json",
        "X-Ms-Client-Version": "1",
    ]

    // MARK: - grants: no cross-origin redirect, ever

    func testGrantsCancelEveryCrossOriginRedirect() {
        for target in [
            "https://evil.example/token",
            // Even a service-valid host: grant bodies carry refresh tokens.
            "https://graph.microsoft.com/v1.0/token",
            "https://teams.microsoft.com/api/csa/token",
        ] {
            XCTAssertNil(
                CredentialedRedirect.policyDecision(
                    from: Self.tokenFrom,
                    to: URL(string: target)!,
                    method: "POST", headers: Self.credentialedHeaders,
                    services: [.graph, .teams, .csa, .chat],
                    grantsOnly: true),
                "grant redirect to \(target)")
        }
    }

    func testGrantsKeepSameOrigin() {
        let to = URL(
            string: "https://login.microsoftonline.com/common/oauth2/v2.0/other")!
        XCTAssertEqual(
            CredentialedRedirect.policyDecision(
                from: Self.tokenFrom, to: to,
                method: "POST", headers: Self.credentialedHeaders,
                services: [], grantsOnly: true),
            Self.credentialedHeaders)
    }

    // MARK: - authenticated writes: no cross-origin redirect by default

    func testWritesCancelCrossOriginRedirects() {
        let targets = [
            "https://evil.example/put",
            "https://emea.ng.msg.teams.microsoft.com/v1/other",
            "https://graph.microsoft.com/v1.0/other",
        ]
        for method in ["POST", "PUT", "PATCH", "DELETE", "post"] {
            for target in targets {
                XCTAssertNil(
                    CredentialedRedirect.policyDecision(
                        from: Self.chatFrom,
                        to: URL(string: target)!,
                        method: method,
                        headers: Self.credentialedHeaders.merging(
                            Self.plainHeaders) { a, _ in a },
                        services: [.graph, .teams, .csa, .chat],
                        grantsOnly: false),
                    "\(method) redirect to \(target)")
            }
        }
    }

    func testWritesKeepSameOrigin() {
        let to = URL(
            string: "https://amer.ng.msg.teams.microsoft.com/v1/users/ME/conversations/19:x/messages")!
        let headers = Self.credentialedHeaders.merging(Self.plainHeaders) {
            a, _ in a
        }
        XCTAssertEqual(
            CredentialedRedirect.policyDecision(
                from: Self.chatFrom, to: to,
                method: "PUT", headers: headers,
                services: [.chat], grantsOnly: false),
            headers)
    }

    // MARK: - reads: explicit service-specific targets only

    func testReadsFollowServiceValidTargetsStripped() {
        let to = URL(
            string: "https://emea.ng.msg.teams.microsoft.com/v1/users/ME/conversations")!
        let headers = Self.credentialedHeaders.merging(Self.plainHeaders) {
            a, _ in a
        }
        let forwarded = CredentialedRedirect.policyDecision(
            from: Self.chatFrom, to: to,
            method: "GET", headers: headers,
            services: [.chat], grantsOnly: false)
        XCTAssertNotNil(forwarded)
        XCTAssertEqual(forwarded, Self.plainHeaders)
    }

    func testReadsCancelServiceInvalidTargets() {
        // Graph token must not ride — not even stripped — to a host outside
        // the session's service allowlist.
        let to = URL(string: "https://teams.microsoft.com/api/other")!
        XCTAssertNil(CredentialedRedirect.policyDecision(
            from: Self.graphFrom, to: to,
            method: "GET", headers: Self.credentialedHeaders,
            services: [.graph], grantsOnly: false))
        // Evil hosts cancel under every allowlist.
        let evil = URL(string: "https://evil.example/x")!
        XCTAssertNil(CredentialedRedirect.policyDecision(
            from: Self.graphFrom, to: evil,
            method: "GET", headers: Self.credentialedHeaders,
            services: [.graph, .teams, .csa, .chat], grantsOnly: false))
    }

    func testReadsCancelUnsafeTargets() {
        for target in [
            "http://graph.microsoft.com/v1.0/me",
            "https://user@graph.microsoft.com/v1.0/me",
            "https://graph.microsoft.com:8443/v1.0/me",
        ] {
            XCTAssertNil(
                CredentialedRedirect.policyDecision(
                    from: Self.graphFrom,
                    to: URL(string: target)!,
                    method: "GET", headers: Self.credentialedHeaders,
                    services: [.graph], grantsOnly: false),
                "read redirect to \(target)")
        }
    }

    func testReadsKeepSameOrigin() {
        let to = URL(string: "https://graph.microsoft.com/v1.0/other")!
        XCTAssertEqual(
            CredentialedRedirect.policyDecision(
                from: Self.graphFrom, to: to,
                method: "GET", headers: Self.credentialedHeaders,
                services: [], grantsOnly: false),
            Self.credentialedHeaders)
    }

    // MARK: - caller credential headers

    func testAdditionalCredentialHeadersStripCrossOrigin() {
        let to = URL(
            string: "https://emea.ng.msg.teams.microsoft.com/v1/other")!
        let headers = ["X-Client-Secret": "s3cr3t"].merging(
            Self.plainHeaders) { a, _ in a }
        // Undeclared: forwards (documents why declaration matters).
        XCTAssertEqual(
            CredentialedRedirect.forwardedHeaders(
                from: Self.chatFrom, to: to, headers: headers),
            headers)
        // Declared: stripped, like the fixed credential list.
        XCTAssertEqual(
            CredentialedRedirect.forwardedHeaders(
                from: Self.chatFrom, to: to, headers: headers,
                additionalCredentialHeaders: ["X-Client-Secret"]),
            Self.plainHeaders)
        // Case-insensitive declaration.
        XCTAssertEqual(
            CredentialedRedirect.forwardedHeaders(
                from: Self.chatFrom, to: to, headers: headers,
                additionalCredentialHeaders: ["x-client-secret"]),
            Self.plainHeaders)
        // The gate honors the declaration on the read path too.
        XCTAssertEqual(
            CredentialedRedirect.policyDecision(
                from: Self.chatFrom, to: to,
                method: "GET", headers: headers,
                services: [.chat], grantsOnly: false,
                additionalCredentialHeaders: ["X-Client-Secret"]),
            Self.plainHeaders)
    }

    // MARK: - method classification + session config

    func testReadMethodClassification() {
        XCTAssertTrue(CredentialedRedirect.isReadMethod("GET"))
        XCTAssertTrue(CredentialedRedirect.isReadMethod("HEAD"))
        XCTAssertTrue(CredentialedRedirect.isReadMethod("get"))
        for m in ["POST", "PUT", "PATCH", "DELETE", "OPTIONS", "post"] {
            XCTAssertFalse(CredentialedRedirect.isReadMethod(m), m)
        }
    }

    func testSessionConfigurationCarriesNoAmbientState() {
        let cfg = CredentialedSession.configuration()
        XCTAssertEqual(cfg.httpCookieAcceptPolicy, .never)
        XCTAssertNil(cfg.httpCookieStorage)
        XCTAssertNil(cfg.urlCredentialStorage)
    }
}
