// A session's machine that hangs: its process blocks for as long as the file is there.
import { existsSync } from "node:fs";
import { defineFacet } from "@earendil-works/pi-roam/v1";

export default defineFacet(() => {
  const file = process.env.OPPI_SCHEDULE_TEST_STUCK;
  while (file && existsSync(file)) Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 50);
});
