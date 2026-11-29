/**
 * The built-in features that ship off (`ask`, background jobs, `subagent`, the SQL explorer),
 * switched on as an owner who opted into them would: the server config's
 * `experimental.durableExtensions`, or what `DurableHarness.bind({ extensionSwitches })` reads. For
 * tests of those features; a test of what a bare session gets leaves them off.
 */
export function featuresOn(): { enabled: string[] } {
  return { enabled: ["ask", "background-jobs", "oppi.sessions", "sql-explorer"] };
}
