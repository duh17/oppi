/** Child processes that must not outlive the server, also when they no longer listen to it. */

import type { ChildProcess } from "node:child_process";

const children = new Set<ChildProcess>();
process.once("exit", killServerChildren);

export function endWithServer(child: ChildProcess): void {
  children.add(child);
  child.once("exit", () => children.delete(child));
}

/** For `execve` too, which replaces the server without its `exit` handlers. */
export function killServerChildren(): void {
  for (const child of children) child.kill("SIGKILL");
}
