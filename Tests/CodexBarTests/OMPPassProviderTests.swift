import Foundation
import Testing
@testable import CodexBar
@testable import CodexBarCLI
@testable import CodexBarCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Answers each account's requests like Stencil Cloud and records whether requests overlapped.
private actor OMPPassServer {
    var usedFraction = "1.0158"
    var resetsAt = "null"
    var credits = 1
    private var active = 0
    private(set) var maximumActive = 0

    func reply(usedFraction: String, resetsAt: String, credits: Int) {
        self.usedFraction = usedFraction
        self.resetsAt = resetsAt
        self.credits = credits
    }

    func body(authorization: String?) async throws -> Data {
        self.active += 1
        self.maximumActive = max(self.maximumActive, self.active)
        try await Task.sleep(for: .milliseconds(20))
        self.active -= 1
        let workspace = authorization == "Bearer omp-work" ? "wrk_work" : "wrk_personal"
        return Data((#"{"workspaceId":"\#(workspace)","plan":{"status":"active","name":"Core"},"#
                + #""windows":{"weekly7d":{"usedFraction":\#(self.usedFraction),"resetsAt":\#(self.resetsAt)}},"#
                + #""resets":{"available":\#(self.credits)}}"#).utf8)
    }
}

/// Runs the bundled plugin in a new runtime per fetch, with storage outside the real config directory.
private struct OMPPassStoredStrategy: ProviderFetchStrategy {
    let server: OMPPassServer
    let storage: URL
    let id = "omppass-storage-test"
    let kind = ProviderFetchKind.apiToken

    func isAvailable(_: ProviderFetchContext) async -> Bool {
        true
    }

    func fetch(_ context: ProviderFetchContext) async throws -> ProviderFetchResult {
        let bundle = try #require(CodexBarCoreResources.bundle)
        let url = try #require(bundle.url(forResource: "omppass", withExtension: "js"))
        let server = self.server
        let runtime = try ProviderPluginRuntime(
            source: String(contentsOf: url, encoding: .utf8),
            resourceBundle: bundle,
            transport: ProviderHTTPTransportHandler { request in
                let url = try #require(request.url)
                let response = try #require(HTTPURLResponse(
                    url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                return try await (
                    server.body(authorization: request.value(forHTTPHeaderField: "Authorization")), response)
            },
            storageDirectory: self.storage)
        let key = try #require(context.env["STENCIL_API_KEY"])
        return try await self.makeResult(
            usage: runtime.fetchUsage(secrets: ["STENCIL_API_KEY": key]), sourceLabel: "api")
    }

    func shouldFallback(on _: any Error, context _: ProviderFetchContext) -> Bool {
        false
    }
}

@MainActor
struct OMPPassProviderTests {
    @Test
    func `app refreshes keep both accounts' limits through false zeros until a credit is spent`() async throws {
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent("omppass-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: storage) }
        let settings = testSettingsStore(
            suiteName: "OMPPassProviderTests-refresh-\(UUID().uuidString)",
            userDefaults: InMemoryUserDefaults(),
            tokenAccountStore: InMemoryTokenAccountStore())
        settings.addTokenAccount(provider: .omppass, label: "Personal", token: "omp-personal")
        settings.addTokenAccount(provider: .omppass, label: "Work", token: "omp-work")
        let store = UsageStore(
            fetcher: UsageFetcher(environment: [:]),
            browserDetection: BrowserDetection(cacheTTL: 0),
            settings: settings,
            startupBehavior: .testing,
            environmentBase: [:])
        let server = OMPPassServer()
        let base = try #require(store.providerSpecs[.omppass])
        store.providerSpecs[.omppass] = ProviderSpec(
            style: base.style,
            isEnabled: { true },
            descriptor: ProviderDescriptor(
                id: .omppass,
                metadata: base.descriptor.metadata,
                branding: base.descriptor.branding,
                tokenCost: base.descriptor.tokenCost,
                fetchPlan: ProviderFetchPlan(
                    sourceModes: [.auto, .api],
                    pipeline: ProviderFetchPipeline { _ in
                        [OMPPassStoredStrategy(server: server, storage: storage)]
                    }),
                cli: base.descriptor.cli),
            makeFetchContext: base.makeFetchContext)

        func refresh(usedFraction: String, resetsAt: String, credits: Int) async throws -> [Double?] {
            await server.reply(usedFraction: usedFraction, resetsAt: resetsAt, credits: credits)
            await store.refreshTokenAccounts(
                provider: .omppass, accounts: settings.tokenAccounts(for: .omppass))
            let snapshots = try #require(store.accountSnapshots[.omppass])
            return snapshots.map { $0.snapshot?.secondary?.usedPercent }
        }
        let reset = String(Int(Date().timeIntervalSince1970) + 3 * 86400)
        #expect(try await refresh(usedFraction: "1.0158", resetsAt: reset, credits: 1) == [100, 100])
        #expect(try await refresh(usedFraction: "0", resetsAt: "null", credits: 1) == [100, 100])
        #expect(try await refresh(usedFraction: "0", resetsAt: "null", credits: 2) == [100, 100])
        #expect(try await refresh(usedFraction: "0", resetsAt: "null", credits: 1) == [0, 0])
        #expect(await server.maximumActive == 1)
    }

    @Test
    func `OMP Pass is opt in and stores its key in the shared API key field`() throws {
        let descriptor = OMPPassProviderDescriptor.descriptor
        #expect(!descriptor.metadata.defaultEnabled)
        #expect(ProviderSelection(argument: "omppass")?.asList == [.omppass])
        #expect(ProviderSelection(argument: "stencil")?.asList == [.omppass])

        let values = try #require(OMPPassProviderDescriptor.spec.scriptValues(
            ProviderCutoverTestSupport.context(environment: ["STENCIL_API_KEY": "omp-fixture"])))
        let encoded = try #require(values.settings["MESSAGES"]?.data(using: .utf8))
        let messages = try JSONDecoder().decode([String: String].self, from: encoded)
        #expect(Set(messages.keys) == Set(OMPPassProviderDescriptor.diagnosticMessages))

        let fixture = try ProviderSettingsDescriptorTests().makeSettingsFixture(suite: "OMPPassProviderTests-field")
        let implementation = try #require(ProviderCatalog.implementation(for: .omppass))
        let fields = implementation.settingsFields(context: fixture.settingsContext(provider: .omppass))
        #expect(fields.map(\.id) == ["omppass-api-key"])
        fields[0].binding.wrappedValue = "omp-fixture"
        #expect(fixture.settings.providerConfig(for: .omppass)?.apiKey == "omp-fixture")
    }

    @Test
    func `omp is used only without a key or when selected`() async {
        let pipeline = OMPPassProviderDescriptor.descriptor.fetchPlan.pipeline
        func strategies(_ mode: ProviderSourceMode, key: String?) async -> [String] {
            await pipeline.resolveStrategies(ProviderCutoverTestSupport.context(
                environment: key.map { ["STENCIL_API_KEY": $0] } ?? [:], sourceMode: mode)).map(\.id)
        }
        #expect(await strategies(.auto, key: nil) == ["omppass.cli"])
        #expect(await strategies(.auto, key: "omp-fixture") == ["omppass.js"])
        #expect(await strategies(.cli, key: "omp-fixture") == ["omppass.cli"])
        #expect(await strategies(.api, key: nil) == ["omppass.js"])
    }

    @Test
    func `omp runs without prompts and failures give safe guidance`() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("omppass-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let context = ProviderCutoverTestSupport.context(environment: ["HOME": home.path, "PATH": home.path])
        let strategy = try OMPPassCLIFetchStrategy(makeRuntime: { [source = Self.pluginSource()] in
            try ProviderPluginRuntime(
                source: source,
                resourceBundle: CodexBarCoreResources.bundle,
                storageDirectory: home.appendingPathComponent("storage"))
        })
        await #expect {
            try await strategy.fetch(context)
        } throws: { error in
            (error as? ProviderFetchClassifiedError)?.message == OMPPassProviderDescriptor.setupMessage
        }

        func install(_ body: String) throws {
            try #require(FileManager.default.createFile(
                atPath: home.appendingPathComponent("omp").path,
                contents: Data("#!/bin/sh\n\(body)\n".utf8),
                attributes: [.posixPermissions: 0o700]))
        }
        try install(#"""
        [ "$*" = "usage --provider stencil --json --no-extensions" ] || exit 2
        echo '{"reports":[{"provider":"stencil","metadata":{"planStatus":"active","subscriptionPlan":"Core"},'
        echo '"limits":[{"id":"stencil:7d","window":{},"amount":{"usedFraction":0.25}}]}]}'
        """#)
        let result = try await strategy.fetch(context)
        #expect(result.sourceLabel == "omp")
        #expect(result.usage.secondary?.usedPercent == 25)

        try install("echo private-marker >&2; exit 1")
        await #expect {
            try await strategy.fetch(context)
        } throws: { error in
            (error as? ProviderFetchClassifiedError)?.kind == .providerUnavailable &&
                !error.localizedDescription.contains("private-marker")
        }
    }

    private static func pluginSource() throws -> String {
        let bundle = try #require(CodexBarCoreResources.bundle)
        let url = try #require(bundle.url(forResource: "omppass", withExtension: "js"))
        return try String(contentsOf: url, encoding: .utf8)
    }

    @Test
    func `each selected account sends only its own key`() async throws {
        for token in ["omp-personal", "omp-work"] {
            let environment = ProviderEnvironmentResolver.resolve(
                base: ["STENCIL_API_KEY": "omp-ambient"],
                provider: .omppass,
                config: ProviderConfig(id: .omppass, apiKey: "omp-config"),
                selectedAccount: ProviderTokenAccount(
                    id: UUID(), label: token, token: token, addedAt: 0, lastUsed: nil))
            let strategy = OMPPassProviderDescriptor.spec.makeStrategy(
                transport: ProviderHTTPTransportHandler { request in
                    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(token)")
                    let url = try #require(request.url)
                    let response = try #require(HTTPURLResponse(
                        url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                    let body = #"{"plan":{"status":"active"},"windows":{"weekly7d":{"usedFraction":0.25}}}"#
                    return (Data(body.utf8), response)
                })
            let result = try await strategy.fetch(ProviderCutoverTestSupport.context(environment: environment))
            #expect(result.usage.secondary?.usedPercent == 25)
        }
    }
}
