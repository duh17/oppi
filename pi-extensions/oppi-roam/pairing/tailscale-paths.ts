// Where Tailscale's command can be, and nowhere else is it looked for. `call`: how a person calls it in a terminal.
// A module of its own, so that a test's copy of this plugin can name a made-up one.

export type Place = { readonly path: string; readonly call: string };

/** The Mac's app is its own command, from the App Store too: `/Applications` has no other. */
const APP = "/Applications/Tailscale.app/Contents/MacOS/Tailscale";

export const PLACES: readonly Place[] = [
  ...["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin", "/usr/sbin", "/usr/local/sbin", "/snap/bin", "/run/current-system/sw/bin"].map((folder) => ({ path: `${folder}/tailscale`, call: "tailscale" })),
  { path: APP, call: APP },
];
