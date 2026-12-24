/** What the shared modules need of a log. Whoever passes one owns redaction: errors go in as thrown. */
export interface EventLog {
  info: (event: string, context?: Record<string, unknown>) => void;
  warn: (event: string, context?: Record<string, unknown>) => void;
}
