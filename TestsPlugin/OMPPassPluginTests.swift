import Foundation
import Testing
@testable import CodexBarCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct OMPPassPluginTests {
    @Test(arguments: BundledPluginTestSupport.engines)
    func `limits, plan, renewal and reset credits are mapped`(engine: ProviderPluginEngineKind) async throws {
        let usage = try await Self.fetch(engine, body: #"""
        {
          "workspaceId": "wrk_fixture",
          "plan": {"status":"active","tier":"t1","name":"Core","interval":"month","periodEnd":1800324068,"exempt":false},
          "windows": {
            "rolling5h": {"usedFraction":0.42,"resetsAt":1800000000,"state":"ok"},
            "weekly7d": {"usedFraction":0.93,"resetsAt":1800300000,"state":"warning"}
          },
          "resets": {"available":2,"redeemable":2,"credits":[]},
          "pollAfter": 15
        }
        """#)
        #expect(usage.primary?.usedPercent == 42)
        #expect(usage.primary?.windowMinutes == 300)
        #expect(usage.primary?.resetsAt == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(usage.secondary?.usedPercent == 93)
        #expect(usage.secondary?.windowMinutes == 10080)
        #expect(usage.secondary?.resetsAt == Date(timeIntervalSince1970: 1_800_300_000))
        #expect(usage.identity?.providerID == .omppass)
        #expect(usage.identity?.loginMethod == "Core")
        #expect(usage.subscriptionRenewsAt == Date(timeIntervalSince1970: 1_800_324_068))
        #expect(usage.detailRow(label: "Limit Reset Credits")?.value == "2")
    }

    @Test(arguments: BundledPluginTestSupport.engines)
    func `zero without a reset is unknown when there is no earlier reading`(
        engine: ProviderPluginEngineKind) async throws
    {
        let usage = try await Self.fetch(engine, body: #"""
        {
          "plan": {"status":"active","name":"Core"},
          "windows": {
            "rolling5h": {"usedFraction":0,"resetsAt":null,"state":"ok"},
            "weekly7d": {"usedFraction":0,"resetsAt":null,"state":"ok"}
          },
          "resets": {"available":0}
        }
        """#)
        #expect(usage.primary == nil)
        #expect(usage.secondary == nil)
        #expect(usage.extraRateWindows?.map(\.title) == ["5-hour", "Weekly"])
        #expect(usage.extraRateWindows?.allSatisfy { !$0.usageKnown } == true)
        #expect(usage.subscriptionRenewsAt == nil)
        #expect(usage.detailRow(label: "Limit Reset Credits") == nil)
    }

    @Test(arguments: BundledPluginTestSupport.engines)
    func `a false zero keeps the last reading until the window really clears`(
        engine: ProviderPluginEngineKind) async throws
    {
        let reset = 1_800_300_000
        let exhausted = Self.weekly(used: "1.0158", resetsAt: "\(reset)", credits: 1)
        let zero = Self.weekly(used: "0", resetsAt: "null", credits: 1)
        let before = Date(timeIntervalSince1970: 1_800_000_000)
        let after = Date(timeIntervalSince1970: TimeInterval(reset + 1))

        // The same reading survives repeated false zeros, then clears at its reset time.
        let expiring = try await Self.fetchAll(engine, [
            (exhausted, before), (zero, before), (zero, before), (zero, after),
        ])
        #expect(expiring.map(\.secondary?.usedPercent) == [100, 100, 100, 0])
        #expect(expiring[2].secondary?.resetsAt == Date(timeIntervalSince1970: TimeInterval(reset)))
        #expect(expiring[3].secondary?.resetsAt == nil)

        // Spending a reset credit clears the window early.
        let spent = try await Self.fetchAll(engine, [
            (exhausted, before), (Self.weekly(used: "0", resetsAt: "null", credits: 0), before), (zero, before),
        ])
        #expect(spent.map(\.secondary?.usedPercent) == [100, 0, 0])

        // A credit granted while the reading is held moves the baseline, so spending it still clears the window.
        let granted = try await Self.fetchAll(engine, [
            (exhausted, before), (Self.weekly(used: "0", resetsAt: "null", credits: 2), before), (zero, before),
        ])
        #expect(granted.map(\.secondary?.usedPercent) == [100, 100, 0])

        // Another account never inherits the reading.
        let other = Self.weekly(used: "0", resetsAt: "null", credits: 1, workspace: "wrk_other")
        let accounts = try await Self.fetchAll(engine, [(exhausted, before), (other, before)])
        #expect(accounts.map(\.secondary?.usedPercent) == [100, nil])
        #expect(accounts[1].extraRateWindows?.first?.usageKnown == false)
    }

    @Test(arguments: BundledPluginTestSupport.engines)
    func `each account keeps its reading across runtimes and restarts`(
        engine: ProviderPluginEngineKind) async throws
    {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        // Every call uses a new runtime.
        func percent(_ workspace: String, used: String, resetsAt: String) async throws -> Double? {
            let body = Self.weekly(used: used, resetsAt: resetsAt, credits: 1, workspace: workspace)
            return try await Self.fetchAll(engine, [(body, now)], storage: directory)[0].secondary?.usedPercent
        }
        #expect(try await percent("wrk_1", used: "1", resetsAt: "1800300000") == 100)
        #expect(try await percent("wrk_2", used: "0.25", resetsAt: "1800300000") == 25)
        #expect(try await percent("wrk_1", used: "0", resetsAt: "null") == 100)
        #expect(try await percent("wrk_2", used: "0", resetsAt: "null") == 25)

        // Overlapping access would make storage unavailable, so accounts refresh one at a time.
        let support = OMPPassProviderDescriptor.descriptor.credentials?.tokenAccountSupport
        #expect(support?.minimumDelayBetweenAccountRefreshes == .zero)
    }

    @Test(arguments: BundledPluginTestSupport.engines)
    func `unusable storage does not fail a valid response`(engine: ProviderPluginEngineKind) async throws {
        let file = Self.temporaryDirectory()
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let body = Self.weekly(used: "0.25", resetsAt: "1800300000", credits: 0)
        let usage = try await Self.fetchAll(
            engine, [(body, Date(timeIntervalSince1970: 1_800_000_000))], storage: file)
        #expect(usage[0].secondary?.usedPercent == 25)
    }

    @Test(arguments: BundledPluginTestSupport.engines)
    func `null sections, zero timestamps and inactive plans are tolerated`(
        engine: ProviderPluginEngineKind) async throws
    {
        let usage = try await Self.fetch(engine, body: #"""
        {
          "plan": {"status":"past_due","name":"Core","periodEnd":1800324068},
          "windows": {"rolling5h":null,"weekly7d":{"usedFraction":0.5,"resetsAt":0}},
          "resets": null
        }
        """#)
        #expect(usage.primary == nil)
        #expect(usage.secondary?.usedPercent == 50)
        #expect(usage.secondary?.resetsAt == nil)
        #expect(usage.subscriptionRenewsAt == nil)
    }

    @Test(arguments: BundledPluginTestSupport.engines)
    func `unmetered accounts show the plan without inventing a quota`(engine: ProviderPluginEngineKind) async throws {
        let usage = try await Self.fetch(engine, body: #"{"plan":{"status":"active","name":"Team","exempt":true}}"#)
        #expect(usage.primary == nil)
        #expect(usage.secondary == nil)
        #expect(usage.identity?.loginMethod == "Team")
    }

    @Test(arguments: BundledPluginTestSupport.engines)
    func `an account without a pass is not shown as an unused quota`(engine: ProviderPluginEngineKind) async {
        await #expect {
            try await Self.fetch(
                engine,
                body: #"{"plan":{"status":"none"},"windows":{"rolling5h":{"usedFraction":0,"resetsAt":null}}}"#)
        } throws: { error in
            (error as? ProviderFetchClassifiedError)?.message == "No active OMP Pass on this account."
        }
    }

    @Test(arguments: BundledPluginTestSupport.engines)
    func `invalid responses do not expose server contents`(engine: ProviderPluginEngineKind) async {
        for body in [
            "not-json", "[]", "{}", #"{"plan":{"status":"active"}}"#,
            #"{"plan":{},"windows":{"rolling5h":{"usedFraction":"private-response-marker"}}}"#,
            #"{"plan":{},"windows":{"rolling5h":{"usedFraction":-1}}}"#,
            #"{"plan":{},"windows":{"rolling5h":{"usedFraction":0,"resetsAt":"private-response-marker"}}}"#,
        ] {
            await #expect {
                try await Self.fetch(engine, body: body)
            } throws: { error in
                (error as? ProviderFetchClassifiedError)?.kind == .parseFailure &&
                    !error.localizedDescription.contains("private-response-marker")
            }
        }
    }

    @Test(arguments: BundledPluginTestSupport.engines)
    func `HTTP failures are classified without server messages`(engine: ProviderPluginEngineKind) async {
        for status in [401, 403, 429, 500, 404] {
            let kind: ProviderFetchClassifiedError.Kind = switch status {
            case 401: .authenticationExpired
            case 403: .permissionDenied
            case 429: .rateLimited
            case 500: .providerUnavailable
            default: .apiFailure
            }
            await #expect {
                try await Self.fetch(engine, body: "private-response-marker", status: status)
            } throws: { error in
                (error as? ProviderFetchClassifiedError)?.kind == kind &&
                    !error.localizedDescription.contains("private-response-marker")
            }
        }
    }

    @Test(arguments: BundledPluginTestSupport.engines)
    func `omp reports map like the endpoint and share its false zero handling`(
        engine: ProviderPluginEngineKind) async throws
    {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let usage = try await Self.report(
            engine, Self.ompReport(weekly: "1.0158", resetsAt: "1800300000000"), storage: directory, now: now)
        #expect(usage.primary?.usedPercent == 42)
        #expect(usage.primary?.resetsAt == nil)
        #expect(usage.secondary?.usedPercent == 100)
        #expect(usage.secondary?.resetsAt == Date(timeIntervalSince1970: 1_800_300_000))
        #expect(usage.identity?.loginMethod == "Core")
        #expect(usage.identity?.accountEmail == nil)
        #expect(usage.detailRow(label: "Limit Reset Credits")?.value == "1")

        let falseZero = try await Self.report(
            engine, Self.ompReport(weekly: "0", resetsAt: "null"), storage: directory, now: now)
        #expect(falseZero.secondary?.usedPercent == 100)
    }

    @Test(arguments: BundledPluginTestSupport.engines)
    func `omp reports without usage explain what to do`(engine: ProviderPluginEngineKind) async {
        let cases: [(String, ProviderFetchClassifiedError.Kind)] = [
            (#"{"reports":[],"accountsWithoutUsage":[]}"#, .missingCredential),
            (#"{"reports":[],"accountsWithoutUsage":[{"email":"private-marker"}]}"#, .providerUnavailable),
            (#"{"reports":[{"provider":"stencil","limits":"private-marker"}]}"#, .parseFailure),
            ("private-marker", .parseFailure),
        ]
        for (body, kind) in cases {
            await #expect {
                try await Self.report(engine, body)
            } throws: { error in
                (error as? ProviderFetchClassifiedError)?.kind == kind &&
                    !error.localizedDescription.contains("private-marker")
            }
        }
    }

    private static func ompReport(weekly: String, resetsAt: String) -> String {
        #"""
        {"reports":[{"provider":"stencil","limits":[
          {"id":"stencil:5h","window":{"id":"5h"},"amount":{"usedFraction":0.42}},
          {"id":"stencil:7d","window":{"id":"7d","resetsAt":\#(resetsAt)},"amount":{"usedFraction":\#(weekly)}}],
          "resetCredits":{"availableCount":1},
          "metadata":{"workspaceId":"wrk_fixture","subscriptionPlan":"Core","planStatus":"active",
            "email":"private@example.invalid"}}],"accountsWithoutUsage":[]}
        """#
    }

    /// An omp report must never cause a request.
    private static func report(
        _ engine: ProviderPluginEngineKind,
        _ body: String,
        storage: URL? = nil,
        now: Date = Date()) async throws -> UsageSnapshot
    {
        let directory = storage ?? Self.temporaryDirectory()
        defer { if storage == nil { try? FileManager.default.removeItem(at: directory) } }
        let runtime = try BundledPluginTestSupport.runtime(
            "omppass", engine: engine, transport: ProviderHTTPTransportHandler { _ in
                Issue.record("Unexpected request")
                throw URLError(.badURL)
            }, storageDirectory: directory)
        return try await runtime.fetchUsage(settings: ["OMP_USAGE": body], now: now)
    }

    private static func weekly(
        used: String,
        resetsAt: String,
        credits: Int,
        workspace: String = "wrk_fixture") -> String
    {
        #"{"workspaceId":"\#(workspace)","plan":{"status":"active","name":"Core"},"#
            + #""windows":{"weekly7d":{"usedFraction":\#(used),"resetsAt":\#(resetsAt)}},"#
            + #""resets":{"available":\#(credits)}}"#
    }

    /// Fetches each body in turn through one runtime, as repeated refreshes do.
    private static func fetchAll(
        _ engine: ProviderPluginEngineKind,
        _ steps: [(body: String, now: Date)],
        storage: URL? = nil) async throws -> [UsageSnapshot]
    {
        let directory = storage ?? Self.temporaryDirectory()
        defer { if storage == nil { try? FileManager.default.removeItem(at: directory) } }
        let bodies = BodyQueue(steps.map(\.body))
        let runtime = try BundledPluginTestSupport.runtime(
            "omppass", engine: engine, transport: ProviderHTTPTransportHandler { request in
                let url = try #require(request.url)
                let response = try #require(HTTPURLResponse(
                    url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                return await (Data(bodies.next().utf8), response)
            }, storageDirectory: directory)
        var snapshots: [UsageSnapshot] = []
        for step in steps {
            try await snapshots.append(runtime.fetchUsage(
                secrets: ["STENCIL_API_KEY": "omp-fixture"], now: step.now))
        }
        return snapshots
    }

    private static func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("omppass-\(UUID().uuidString)")
    }

    private actor BodyQueue {
        private var bodies: [String]
        init(_ bodies: [String]) { self.bodies = bodies }
        func next() -> String { self.bodies.removeFirst() }
    }

    private static func fetch(
        _ engine: ProviderPluginEngineKind,
        body: String,
        status: Int = 200) async throws -> UsageSnapshot
    {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try BundledPluginTestSupport.runtime(
            "omppass", engine: engine, transport: ProviderHTTPTransportHandler { request in
                #expect(request.url?.absoluteString == "https://cloud.stencil.so/v1/usage")
                #expect(request.httpMethod == "GET")
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer omp-fixture")
                let url = try #require(request.url)
                let response = try #require(HTTPURLResponse(
                    url: url, statusCode: status, httpVersion: nil, headerFields: nil))
                return (Data(body.utf8), response)
            }, storageDirectory: directory)
        return try await runtime.fetchUsage(secrets: ["STENCIL_API_KEY": "omp-fixture"])
    }
}
