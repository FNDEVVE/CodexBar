import Foundation

/// Reads the pass through the signed-in omp CLI, which owns the login and its renewal.
struct OMPPassCLIFetchStrategy: ProviderFetchStrategy {
    let id = "omppass.cli"
    let kind = ProviderFetchKind.cli
    var makeRuntime: @Sendable () throws -> ProviderPluginRuntime = {
        try ProviderPluginRuntime(bundledPlugin: "omppass")
    }

    func fetch(_ context: ProviderFetchContext) async throws -> ProviderFetchResult {
        let home = context.env["HOME"] ?? NSHomeDirectory()
        let report: Data
        do {
            report = try await CLIUsageCommand.run(
                binary: CLIUsageCommand.resolve(
                    name: "omp",
                    overrideKey: "OMP_CLI_PATH",
                    environment: context.env,
                    // Tern installs its own copy of omp.
                    extraPaths: ["\(home)/Library/Application Support/Tern/omp/bin/omp"]),
                arguments: ["usage", "--provider", "stencil", "--json", "--no-extensions"],
                environment: context.env,
                label: "omp-usage")
        } catch SubprocessRunnerError.binaryNotFound {
            throw ProviderFetchClassifiedError(
                kind: .missingCredential,
                message: UsageFormatter.localized(OMPPassProviderDescriptor.setupMessage))
        } catch is SubprocessRunnerError {
            throw ProviderFetchClassifiedError(
                kind: .providerUnavailable,
                message: UsageFormatter.localized("OMP Pass request failed. Try refreshing later."))
        }
        // The plugin parses both sources, so they share the same window handling.
        var settings = OMPPassProviderDescriptor.spec.scriptSettings(context)
        settings["OMP_USAGE"] = String(bytes: report, encoding: .utf8)
        return try await self.makeResult(
            usage: self.makeRuntime().fetchUsage(settings: settings), sourceLabel: "omp")
    }
}
