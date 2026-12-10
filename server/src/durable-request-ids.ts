/** Native reporters and Oppi admissions own these namespaces, never client turn IDs. */
export const DURABLE_QUEUE_REQUEST_ID_PREFIX = "oppi-queue:";
/** Display-only failure cards. One id per failed run or task, so a retry writes nothing. */
export const DURABLE_FAILURE_REQUEST_ID_PREFIX = "oppi-failure:";
/** The continue that starts the inputs queued behind a failed run, one per failed run. */
export const DURABLE_CONTINUE_REQUEST_ID_PREFIX = "oppi-continue:";
/** The "Switched to" card of an automatic model switch, one per failed run it followed. */
export const DURABLE_SWITCH_REQUEST_ID_PREFIX = "oppi-switch:";
/** The note a restored worktree leaves in its session's context, one per restore. */
export const DURABLE_WORKTREE_RESTORED_REQUEST_ID_PREFIX = "oppi-worktree-restored:";
/** The history an imported Pi session file brought in, one per Pi session id. */
export const DURABLE_PI_IMPORT_REQUEST_ID_PREFIX = "oppi-import:";
export const DURABLE_RESERVED_REQUEST_ID_PREFIXES = [
  "background-job:",
  // The subagent tool: a child's first task, its reports to the parent
  // (`oppi-report:<child conversation>:<answer entry>`, or `oppi-report:<reporter>` for a
  // failure), and `subagent send`.
  "oppi-spawn:",
  "oppi-report:",
  "oppi-send:",
  DURABLE_QUEUE_REQUEST_ID_PREFIX,
  DURABLE_FAILURE_REQUEST_ID_PREFIX,
  DURABLE_CONTINUE_REQUEST_ID_PREFIX,
  DURABLE_SWITCH_REQUEST_ID_PREFIX,
  DURABLE_WORKTREE_RESTORED_REQUEST_ID_PREFIX,
  DURABLE_PI_IMPORT_REQUEST_ID_PREFIX,
] as const;
