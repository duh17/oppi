# Chat Model Selection

Oppi has no top-level server default chat model. When it does not choose an explicit model for a new session, it leaves the model unset. The Pi SDK then uses Pi's normal settings and trace fallback.

Pi settings live in the Pi agent settings file, for example `~/.pi/agent/settings.json`:

```json
{
  "defaultProvider": "openai-codex",
  "defaultModel": "gpt-5.5",
  "defaultThinkingLevel": "xhigh"
}
```

## Pi enabledModels scopes providers

Oppi applies Pi `enabledModels` per provider, to both the `/models` catalog the picker reads and `set_model`:

- A pattern names a provider when it starts with the provider id and a slash (`anthropic/*`, `openai/gpt-*`), or when it matches one of that provider's model ids (`*sonnet*`, `claude-sonnet-4-5`). A trailing thinking level such as `:high` does not affect the name.
- Oppi matches a pattern with no wildcard exactly, so `sonnet` names no provider here, while Pi resolves it loosely when it builds a session's scoped models. Use the model id or a wildcard.
- A named provider offers only the models its patterns match. A pattern can name a provider yet match none of its models, which leaves that provider with no rows.
- A provider no pattern names offers all its models, including local models served from this machine. A newly connected provider therefore appears in the picker without editing Pi settings.

An exact `provider/model` a session already stores still restores while its provider has auth, even when the patterns hide it from the picker. A new session that names no model starts on Pi's default when the catalog lists it, even from a provider no pattern names, and otherwise on the first model in scope. `set_model` uses the same catalog in both engines: a model the picker lists can be set, and one it hides is refused with the rule above.

## Initial model precedence

One shared helper, `resolveInitialChatModel`, resolves the initial model for new Oppi-created chat sessions:

1. Explicit request model.
2. Source session model, when the flow has an origin, selected session, or fork source.
3. No Oppi model. Pi chooses from its settings, existing trace metadata, provider defaults, or first available model.

Before submitting a request, the Oppi CLI resolves `--model` for `session create` and new-session `schedule create` through the server `/models` catalog. The catalog applies Pi `enabledModels` per provider, accepts fuzzy text such as `sonnet`, prefers subscription/OAuth-backed matches over API-key matches, and sends the canonical `provider/model-id` to the server. `--model` can include an optional `:thinking` suffix such as `sonnet:high`. An explicit `--thinking` value wins over that suffix. If no match exists, the CLI error lists the exact available model IDs so an agent can retry with a valid value.

`session create` and `agent create` / `update` also accept Pi tool-policy flags: `--tools` / `-t`, `--exclude-tools` / `-xt`, `--no-tools` / `-nt`, and `--no-builtin-tools` / `-nbt`. Without `--agent`, `session create` writes those values onto the workspace create body as inline `sessionDefaults`. With `--agent`, they go to saved-Agent `overrides`. On `agent create` / `update`, the same flags overlay `sessionDefaults` in `--definition` / `--definition-json`.

## Flow notes

- Workspace “New Session” sends a model only when the caller explicitly selects one. Otherwise, Pi settings choose it.
- Quick sessions start without a model override unless the user chooses one in the current composer.
- Quick-action sessions inherit the selected or source session model when available. Otherwise, Pi settings choose it.
- Fork sessions preserve the source session model before they fall back to Pi settings.
- Local session imports use an explicit request model when present. Otherwise, Pi restores the imported trace’s original model.
- A normal model-picker row changes only the active session. The star selects the same model and persists it as Pi's global default.

## Non-goals

- No top-level `oppi` server `defaultModel` config.
- No per-client hidden default model. Clients should only send a model when the user explicitly chooses one.
