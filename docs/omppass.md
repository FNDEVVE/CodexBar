---
summary: "OMP Pass setup through omp or API keys, multiple accounts, and five-hour and weekly limits."
provider_id: omppass
provider_name: OMP Pass
provider_source: Signed-in omp CLI, or API keys for one or more accounts, for five-hour and weekly limits and limit reset credits.
plugin_scope: Fixed-origin bearer GET or a native omp CLI report for rolling five-hour and weekly fractions, plan, and reset credits, on both engines.
read_when:
  - Configuring OMP Pass usage tracking
  - Debugging Stencil Cloud usage responses
---

# OMP Pass

[OMP Pass](https://pass.omp.sh/) is the Stencil Cloud subscription used by the oh-my-pi coding agent. The provider is
disabled by default; enable it in Settings → Providers.

## omp login

Without an API key, CodexBar runs the installed omp, so signing in to Stencil there (`/login stencil`) is the only
setup:

```bash
omp usage --provider stencil --json --no-extensions
```

omp handles authorization, token renewal and the request. CodexBar never reads omp's or Tern's saved sign-in. The CLI
runs with closed stdin, a private working directory, a 90-second timeout and a 1 MiB output limit. omp can return a
report it cached a few minutes earlier, and does not include the renewal date. With several Stencil logins in omp,
CodexBar shows the first one it reports. omp keeps its credential key in the Keychain; if macOS asks for access, answer
the prompt by running the command in a terminal.

CodexBar looks for `omp` on the login shell's `PATH`, in the usual install locations and in Tern's bundled copy.
`OMP_CLI_PATH` selects a specific executable.

## API key

Create a personal `sk-omp-…` key at [cloud.stencil.so](https://cloud.stencil.so/) and save it in Settings → Providers →
OMP Pass, or use the CLI:

```bash
printf '%s' "$STENCIL_API_KEY" | codexbar config set-api-key --provider omppass --stdin
codexbar usage --provider omppass
```

`STENCIL_API_KEY` is the same variable omp reads. A configured key always selects its own account: if it fails, CodexBar
does not fall back to the omp login. The source modes `api` and `cli` force one path.

## Multiple accounts

Settings → Providers → OMP Pass stores labeled API keys, one per account. The selected key overrides the configured
API key and `STENCIL_API_KEY` for that fetch.

## Usage

With an API key, each refresh makes one read-only bearer-authenticated request. omp reads the same endpoint:

```text
GET https://cloud.stencil.so/v1/usage
```

- `windows.rolling5h` and `windows.weekly7d` provide the used fraction and reset time. A window with
  usage but no reset time shows its percentage without a countdown.
- The endpoint can report an active window as 0% with no reset time for hours, then restore it. CodexBar keeps the
  last reading until its reset time passes, the plan changes or the reset credit count drops. The readings are stored
  per workspace ID in `plugin-storage/omppass.json` beside the CodexBar config file and contain no keys. Without an
  earlier reading, such a window is shown as unavailable instead of 0%.
- `plan.name` is shown as the plan, and `plan.periodEnd` as the renewal date while the plan is active.
- `resets.available` is shown as **Limit Reset Credits**. CodexBar never spends one.

The endpoint reports fractions, not dollars, so CodexBar shows no spend. An account without a pass reports an error
instead of an unused quota.
