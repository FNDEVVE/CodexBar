function _nullishCoalesce(lhs, rhsFn) {
  if (lhs != null) {
    return lhs;
  } else {
    return rhsFn();
  }
}
function _optionalChain(ops) {
  let lastAccessLHS = undefined;
  let value = ops[0];
  let i = 1;
  while (i < ops.length) {
    const op = ops[i];
    const fn = ops[i + 1];
    i += 2;
    if ((op === "optionalAccess" || op === "optionalCall") && value == null) {
      return undefined;
    }
    if (op === "access" || op === "optionalAccess") {
      lastAccessLHS = value;
      value = fn(value);
    } else if (op === "call" || op === "optionalCall") {
      value = fn((...args) => value.call(lastAccessLHS, ...args));
      lastAccessLHS = undefined;
    }
  }
  return value;
}
defineProvider({
  id: "omppass",
  name: "OMP Pass",
  endpoints: ["https://cloud.stencil.so"],
  settings: [
    { key: "STENCIL_API_KEY", title: "API key", type: "secure" },
    { key: "MESSAGES", title: "OMP Pass", type: "plain" },
    { key: "OMP_USAGE", title: "omp usage report", type: "plain" },
  ],
  capabilities: ["http-status", "persistent-storage"],
  async fetchUsage(ctx) {
    const messages = JSON.parse(ctx.settings.get("MESSAGES") || "{}");
    const message = (key) => messages[key] || key;
    const fail = () => {
      throw ctx.fail.parseFailure(
        message("OMP Pass returned an unrecognized response. Update CodexBar and try again."),
      );
    };
    const object = (value) => (value && typeof value === "object" && !Array.isArray(value) ? value : fail());
    // Timestamps are Unix seconds.
    const date = (value) => {
      if (value === undefined || value === null) return undefined;
      if (typeof value !== "number" || !Number.isFinite(value)) return fail();
      return value > 0 ? new Date(value * 1000) : undefined;
    };

    const parse = (text) => {
      let parsed;
      try {
        parsed = JSON.parse(text);
      } catch (error) {
        void error;
        return fail();
      }
      return object(parsed);
    };

    const cloud = async () => {
      const response = await ctx.http.get("https://cloud.stencil.so/v1/usage", {
        headers: { Authorization: `Bearer ${ctx.settings.getSecret("STENCIL_API_KEY")}` },
      });
      if (response.status === 401) throw ctx.fail.authenticationExpired(message("Check your API key in Settings."));
      if (response.status === 403) throw ctx.fail.permissionDenied(message("Check your API key in Settings."));
      if (response.status === 429)
        throw ctx.fail.rateLimited(message("OMP Pass is rate limiting requests. Try again later."));
      if (response.status >= 500)
        throw ctx.fail.providerUnavailable(message("OMP Pass request failed. Try refreshing later."));
      if (response.status !== 200) throw ctx.fail.apiFailure(message("OMP Pass request failed. Try refreshing later."));
      return parse(response.bodyText);
    };
    // `omp usage --provider stencil --json` reports the same response, normalized. Convert it back.
    const omp = (text) => {
      const { reports, accountsWithoutUsage } = parse(text);
      if (!Array.isArray(reports)) return fail();
      const found = reports.find((entry) => object(entry).provider === "stencil");
      if (!found) {
        throw Array.isArray(accountsWithoutUsage) && accountsWithoutUsage.length > 0
          ? ctx.fail.providerUnavailable(message("OMP Pass request failed. Try refreshing later."))
          : ctx.fail.missingCredential(message("Add an API key, or sign in to Stencil in omp."));
      }
      const report = object(found);
      const metadata = object(_nullishCoalesce(report.metadata, () => ({})));
      const windows = {};
      if (!Array.isArray(report.limits)) return fail();
      for (const entry of report.limits) {
        const limit = object(entry);
        const name = { "stencil:5h": "rolling5h", "stencil:7d": "weekly7d" }[String(limit.id)];
        if (!name) continue;
        const { resetsAt } = object(limit.window);
        windows[name] = {
          usedFraction: object(limit.amount).usedFraction,
          resetsAt: typeof resetsAt === "number" ? resetsAt / 1000 : resetsAt,
        };
      }
      return {
        workspaceId: metadata.workspaceId,
        // omp describes an unmetered account only with a note.
        plan: { status: metadata.planStatus, name: metadata.subscriptionPlan, exempt: Array.isArray(report.notes) },
        windows,
        resets: { available: object(_nullishCoalesce(report.resetCredits, () => ({}))).availableCount },
      };
    };
    const report = ctx.settings.get("OMP_USAGE");
    const body = report ? omp(report) : await cloud();
    const plan = object(body.plan);
    if (plan.status === "none") throw ctx.fail.apiFailure(message("No active OMP Pass on this account."));

    const available = object(_nullishCoalesce(body.resets, () => ({}))).available;
    const resets = typeof available === "number" && Number.isSafeInteger(available) && available > 0 ? available : 0;

    // Cloud can report an active window as 0 with no reset time for hours, then restore it. Only its reset time or a
    // spent reset credit really clears a window: until then keep the last reading, and without one the zero is unknown.

    const workspace = typeof body.workspaceId === "string" ? body.workspaceId : undefined;
    let last = null;
    try {
      const saved = workspace && ctx.storage.get(workspace);
      last = saved ? JSON.parse(saved) : null;
    } catch (error) {
      void error; // Storage is best effort: it must not fail a valid response.
    }
    const readings = {};
    const unknown = [];

    const windows = object(_nullishCoalesce(body.windows, () => ({})));
    const rateWindow = (name, title, windowMinutes) => {
      const value = windows[name];
      if (value === undefined || value === null) return undefined;
      const { usedFraction, resetsAt } = object(value);
      if (typeof usedFraction !== "number" || !Number.isFinite(usedFraction) || usedFraction < 0) return fail();
      let reset = date(resetsAt);
      let used = usedFraction;
      if (!reset && used === 0) {
        const reading =
          _optionalChain([last, "optionalAccess", (_) => _.plan]) === plan.name
            ? _optionalChain([last, "optionalAccess", (_2) => _2.windows, "access", (_3) => _3[name]])
            : undefined;
        if (!last || !reading) {
          unknown.push({ id: name, title, usageKnown: false, usedPercent: 0, windowMinutes });
          return undefined;
        }
        if (resets >= last.resets && reading.resetsAt > ctx.date.now().getTime()) {
          used = reading.usedFraction;
          reset = new Date(reading.resetsAt);
        }
      }
      readings[name] = { usedFraction: used, resetsAt: reset ? reset.getTime() : 0 };
      return { usedPercent: used * 100, windowMinutes, resetsAt: reset };
    };
    const primary = rateWindow("rolling5h", "5-hour", 5 * 60);
    const secondary = rateWindow("weekly7d", "Weekly", 7 * 24 * 60);
    try {
      if (workspace && Object.keys(readings).length > 0) {
        ctx.storage.set(workspace, JSON.stringify({ plan: plan.name, resets, windows: readings }));
      } else if (workspace) {
        ctx.storage.remove(workspace);
      }
    } catch (error) {
      void error;
    }
    // Unmetered accounts may omit both windows.
    if (!primary && !secondary && unknown.length === 0 && plan.exempt !== true) return fail();

    return {
      primary,
      secondary,
      extraWindows: unknown,
      identity: { loginMethod: typeof plan.name === "string" ? plan.name : "OMP Pass" },
      subscriptionRenewsAt: plan.status === "active" ? date(plan.periodEnd) : undefined,
      details:
        resets > 0 ? [{ rows: [{ label: "Limit Reset Credits", value: ctx.format.number(resets) }] }] : undefined,
      dataConfidence: "exact",
    };
  },
});
