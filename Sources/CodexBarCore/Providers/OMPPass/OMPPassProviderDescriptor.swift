import Foundation

public enum OMPPassProviderDescriptor {
    static let setupMessage = "Add an API key, or sign in to Stencil in omp."
    static let diagnosticMessages = [
        Self.setupMessage,
        "Check your API key in Settings.",
        "No active OMP Pass on this account.",
        "OMP Pass is rate limiting requests. Try again later.",
        "OMP Pass request failed. Try refreshing later.",
        "OMP Pass returned an unrecognized response. Update CodexBar and try again.",
    ]

    public static let descriptor = Self.spec.makeDescriptor(
        fetchPlan: ProviderFetchPlan(
            sourceModes: [.auto, .api, .cli],
            pipeline: ProviderFetchPipeline(resolveStrategies: { context in
                // A saved account or key selects its own pass, so it never falls back to the omp login.
                switch context.sourceMode {
                case .cli where context.selectedTokenAccountID == nil: [OMPPassCLIFetchStrategy()]
                case .auto where Self.spec.apiKey(environment: context.env) == nil: [OMPPassCLIFetchStrategy()]
                default: [Self.apiStrategy]
                }
            })))
    private static let apiStrategy = Self.spec.makeStrategy()
    public static let spec = PluginProviderSpec(
        id: .omppass,
        displayName: "OMP Pass",
        sessionLabel: "5-hour",
        weeklyLabel: "Weekly",
        dashboardURL: "https://cloud.stencil.so/",
        color: .init(hex: 0xF97316),
        confetti: [0xF97316, 0xFAFAFA, 0x0D0D0D],
        noDataMessage: "No cost history data.",
        environmentKey: "STENCIL_API_KEY",
        missingCredentialMessage: { _ in UsageFormatter.localized(Self.setupMessage) },
        tokenAccountSupport: TokenAccountSupport(
            title: "API keys",
            subtitle: "Store multiple OMP Pass API keys.",
            placeholder: "Paste API key…",
            injection: .environment(key: "STENCIL_API_KEY"),
            requiresManualCookieSource: false,
            cookieName: nil,
            // One account at a time: plugin storage rejects overlapping access instead of waiting.
            minimumDelayBetweenAccountRefreshes: .zero),
        presentation: ProviderUsagePresentation(primaryBindingQuotaLanes: [.secondary]),
        aliases: ["omp-pass", "stencil"],
        scriptSettings: { _ in
            let messages = Dictionary(uniqueKeysWithValues: Self.diagnosticMessages.map {
                ($0, UsageFormatter.localized($0))
            })
            let data = try? JSONEncoder().encode(messages)
            return ["MESSAGES": data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"]
        },
        apiKeyField: .init(
            id: "omppass-api-key",
            title: "API key",
            subtitle: Self.setupMessage,
            action: ("omppass-api-keys", "API keys", "https://cloud.stencil.so/")),
        observesTokenAccounts: true)
}
