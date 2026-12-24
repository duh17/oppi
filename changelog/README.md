# Changelog fragments

Entries for the next release live here, one file per change. The release cut moves them into [`CHANGELOG.md`](../CHANGELOG.md). Two branches that each add a fragment never edit the same file, so they merge without a conflict.

## Add a fragment

- Put the fragment in the folder for its section: `added`, `changed`, `fixed`, `removed`, or `migration-notes`. A change that belongs in two sections adds a fragment to each.
- Name it after the change, such as `fixed/outline-jump-long-chat.md`. A name another change already uses is a conflict.
- Its content is the bullet itself, such as `- **Client:** …`. One file may hold several bullets for one change.
- When later work changes an unreleased feature, edit or delete its fragment. Do not add one that contradicts it.

Within a section, fragments appear in file-name order. The release lane may rename them to set the order.

## What to write

An entry tells someone who runs Oppi what is different after they update. Write it for people who use the app and server, not for a reviewer of the diff.

- **Include** what a user, operator, or extension author can notice. That covers new or changed behavior, noticeable speed changes, fixes for bugs that reached a shipped build, security and privacy fixes, removals, and anything that needs action on update.
- **Leave out** refactors, renames, test and CI work, contributor scripts, and internal storage layout. Also leave out bugs that appeared and were fixed in the same unreleased cycle. When a refactor changes what users see, describe only that change.
- **One bullet per feature or fix, in one or two sentences.** Say what changed and where: the screen, setting, command, or API. Do not explain how it works.
- **Keep each bullet to 320 visible characters.** Link labels count, but link targets and inline code do not. Put edge cases, limits, and wire details in `docs/` or the commit message.
- **Link a doc only when a page exists.** A link to `docs/` is optional. Never add a page just to link it.
- **Migration notes** hold whatever needs action or breaks a mixed-version setup. That means version requirements, breaking protocol changes, irreversible data migrations, and config changes.

Start each bullet with a scope:

- **Client:** the iPhone and iPad app, its UI, onboarding, settings, and TestFlight behavior.
- **Server:** the CLI, pairing, sessions, policy, storage, telemetry, extensions, and the npm package.
- **Protocol:** wire changes that need both a server and an app update.
- **Docs:** README, setup, security, release, and troubleshooting docs.
- **Build:** what you need to build Oppi from source.
- **Compatibility:** which app and server versions work together.

Example:

```markdown
### Changed

- **Client:** **Settings → Chat → Style** picks Full, Compact, or Chat. It replaces the Compact Turns toggle.

### Fixed

- **Client:** A server reached through the in-app Tailscale proxy no longer stays on "Connecting…" after a slow first launch. The app now retries on its own until it connects.
- **Client:** Tapping a notification while another chat is open shows the tapped session instead of an empty timeline.

### Migration notes

- **Compatibility:** Build 55 requires `oppi-server@0.52.0`. Update the app and the server together.
```

## Check fragments

```bash
bun scripts/release/changelog.ts check                    # bullet length and links
bun scripts/release/changelog.ts preview                  # print the next release's sections
bun scripts/release/changelog.ts cut --version 0.56.0     # write them into CHANGELOG.md, delete the fragments
```

`check` fails when a fragment bullet is over 320 visible characters. It also fails on a relative link or heading anchor that does not resolve, in a fragment or in the newest release of `CHANGELOG.md`. The pre-push hook runs it when `changelog`, `CHANGELOG.md`, or `docs` change.

## Cut a release

`cut` adds `## [0.56.0] - <today>` below `[Unreleased]`. Pass `--date YYYY-MM-DD` to set another date.

Before you commit the cut, tidy the new section:

- Merge related fragments into one bullet per feature.
- Collapse the compatibility notes into one bullet.
- Write the release's target line and summary under the heading.

Then run `check` and commit `CHANGELOG.md` with the deleted fragments in the cut commit.
