# Sandbox workspaces

A sandbox workspace runs an agent's file tools and shell commands in a local [Gondolin](https://github.com/earendil-works/gondolin) Linux micro-VM. The agent can read and change one project folder without access to the rest of the host's files or its environment. The model loop, provider credentials, and session storage stay on the host.

## Set up

Install QEMU on the server host:

```bash
brew install qemu                 # macOS
sudo apt install qemu-system-arm  # Debian/Ubuntu on ARM64
```

In the app, create a workspace, turn on **Sandbox**, and pick a project folder, or leave it empty for `~/sandbox/<slug>` on the host. The first session boots the VM. The agent sees the folder at `/workspace/<slug>`; host paths are not in its prompt.

## What the VM can reach

| Surface | Default | Change it |
|---|---|---|
| Files | Only the workspace folder is mounted. `read`, `edit`, `write`, `ls`, `find`, and `grep` refuse a path outside it. | Pick another folder |
| Secret files | Hidden from the mount, the same credentials the file editor refuses to open for editing: anywhere, `.ssh`, `.aws`, `.azure`, `.gnupg`, `.kube`, `.pi`, `.env*` (but not `.env.example`, `.env.sample`, `.env.template`), `.envrc`, `.npmrc`, `.netrc`, `.pypirc`, `.pgpass`, `.git-credentials`, `auth.json`, `.docker/config.json`, `*.pem`, `*.key`, `*.p12`, `*.pfx`; under the home, also `~/.docker`, `~/.password-store`, `~/.config/gh`, `~/.config/gcloud`, `~/.config/op`, `~/.local/share/keyrings`, and the Claude, Cargo, RubyGems, Terraform, and Vault logins. Oppi's data folder (`~/.config/oppi` or `OPPI_DATA_DIR`) and Pi's agent folder (`~/.pi` or `PI_CODING_AGENT_DIR`) are hidden whole when the workspace folder contains them. | Keep secrets outside the project |
| `bash` | Runs in the VM, in the mounted folder | |
| Network | All HTTP and TLS egress is allowed until you edit **Allowed Hosts** | [Network access](#network-access) |
| Provider keys | Never in the VM. Model calls run on the host. | Use `sandboxConfig.env` for non-secret values such as `PATH`, never credentials |
| Context | The workspace's `AGENTS.md` and `CLAUDE.md`, **Workspace Settings → Instructions**, and the workspace's `.agents/skills` and `.pi/skills` folders. Global host files (`~/.pi/agent/AGENTS.md`, global skills, your `SYSTEM.md`) are not shown to it. | Put instructions in `AGENTS.md` or the workspace prompt |
| Extensions | Only those that declare the sandbox runtime, such as `ask` | [Host extensions](#host-extensions) |
| MCP servers | None | [MCP servers in a sandbox](#mcp-servers-in-a-sandbox) |

Start a new session after you change the folder, hosts, or environment. A running session keeps its VM. The VM stops 15 minutes after the workspace's last sandbox session stops.

## Network access

Open **Workspace Settings → Network Access**, edit **Allowed Hosts**, and tap **Save**.

| Allowed Hosts | Result |
|---|---|
| Never edited | Allow all HTTP and TLS egress |
| Empty | Deny all |
| One host per line, wildcards allowed (`*.github.com`) | Allow those hosts |
| `*` | Allow all |

An allowed host can receive anything the VM can read, so treat each one as a place data can leak to. Do not add a model provider's API host to make the agent work: model requests run on the host.

## Host extensions

Pi extensions and Oppi plugins run in the server process on the host. Their tools reach host files, commands, and the network without the VM's limits, so a sandbox session loads one only in these cases:

| Extension | Loads when |
|---|---|
| A Pi extension whose `package.json` declares `"oppi": { "classicRuntimes": ["host", "sandbox"] }`, such as `ask` | It is enabled |
| A [plugin](extensions/plugins.md) whose extension lists `"sandbox"` in `runtimes` | It is enabled |
| Any other enabled extension or plugin | The workspace's `sandboxConfig.hostExtensions` lists its ID |
| A plugin an Agent names | You start that Agent's session |

To opt one in, take its `id` from `oppi extensions list --json` and write the whole sandbox config:

```bash
oppi workspace get research --json        # copy the saved sandboxConfig
cat > /tmp/sandbox.json <<'JSON'
{ "sandboxConfig": { "allowedHosts": ["*"], "hostExtensions": ["extension_3f9c…"] } }
JSON
oppi workspace update research --definition /tmp/sandbox.json
```

Send `"hostExtensions": []` to clear the list. The session's prompt tells the agent which of its tools run on the host.

A package inside the workspace folder, the folder's `.pi` included, loads only by opt-in, whatever it declares. Outside `.pi`, the guest can then change code that runs on the host. When a session leaves out such a package although it declares the sandbox runtime, the session's warnings name it and the ID that opts it in.

## MCP servers in a sandbox

A sandbox loads only the global MCP servers you turn on under **Workspace Settings → MCP Servers**. The workspace's own `.pi/mcp.json` is never read, so the agent cannot add servers.

| Server | Runs | Allowed when |
|---|---|---|
| HTTP (`url`) | On the host, with its tokens. The agent sees only tool results. | The URL's host matches **Allowed Hosts**. A private or local host (loopback, private ranges, `*.local`, `*.ts.net`) must be listed exactly, not through a wildcard. Headers that run a host command (`!command`) are blocked. |
| stdio (`command`) | Inside the VM. The command must exist in the guest image (Alpine with `node` and `python3`). | Its `env` holds only literal values, which the agent can read. |

A server that is blocked does not load, and the session's `/mcp` lists why.

What you accept when you pick a server:

- An HTTP server acts with your authority on that service, even though the token stays on the host.
- **Allowed Hosts** is checked against the configured URL only. Redirects and OAuth discovery are not rechecked.

A classic sandbox session gets `tool_search` but not `codemode`, so servers on **Code Mode** exposure switch to **Deferred**. A durable sandbox session gets `codemode`; every tool its scripts call runs in the VM.

## Security boundary

Guest code runs in a real Linux VM and never directly on the host. Host files appear only through the mount, HTTP and TLS egress goes through host-side allowlists, and other traffic is dropped.

Gondolin does not defend against a malicious host, VM escape bugs, other local users, side channels, or denial of service. Egress is open until you configure it. Read Gondolin's [security design](https://earendil-works.github.io/gondolin/security/) and [limitations](https://earendil-works.github.io/gondolin/limitations/).

## Troubleshooting

- **A command cannot reach a host:** add the host to **Allowed Hosts** and start a new session.
- **A command cannot read `.env` or `.ssh`:** expected. Secret paths are hidden.
- **A `.pi/skills` Skill is missing:** its entry leads somewhere a sandbox agent can change. Either it goes through another link inside the workspace folder, which the agent can point anywhere, or the Skill is, or lies in, another sandbox workspace's folder, where that workspace's agent can replace it or rewrite its `SKILL.md`. A sandbox on this workspace's own folder, or inside it, does not count: its agent changes nothing this one cannot. Link the Skill to a folder outside every sandbox workspace's folder, or replace the links on its path inside this workspace with real folders. It returns the next time the VM starts.
- **A session does not start, and the error names another sandbox:** this workspace's folder lies inside that sandbox workspace's folder and is reached through a link there. That sandbox's agent can point the link at any folder on the host, which this sandbox would then mount and write to. Replace the link with a real folder, or move this workspace out of the other one's folder. A sandbox inside another sandbox's folder starts while every folder on the way to it there is real.
- **A file tool cannot read `/etc/passwd`:** expected. Use `bash` for the VM's own files.
