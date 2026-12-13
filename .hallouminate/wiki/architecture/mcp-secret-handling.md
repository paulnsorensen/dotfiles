# MCP secret handling — local per-consumer brokers

Managed MCP credentials never enter the daily user's environment or harness
configuration. Every managed Context7, Tavily, and Todoist registration
launches `agent-secret-proxy` with one fixed UNIX-socket path. A separate system
service owns the reusable credential and enforces the consumer's MCP tool
ceiling.

## Trust boundary

- The **daily user** launches harnesses and is assumed adversarial.
- Each **broker service identity** owns one upstream consumer and no other
  credential.
- The **operator identity** is distinct from the daily user and alone can open
  the control socket used for mutation approval.
- Root and the OS service manager remain trusted.

The installer creates separate request and control sockets with mode `0600` and
different owners. The broker binds both sockets as root, then permanently drops
to the service identity before accepting traffic
(`scripts/agent-secret-broker.py`, `Broker.start`).

CPython's `socket` module has no `getpeereid()` and exposes neither the
constant nor a helper for macOS peer-credential lookup. On Darwin the broker
reads peer UID via `getsockopt(SOL_LOCAL, LOCAL_PEERCRED)` into a
`struct xucred` (`scripts/agent-secret-broker.py:30-33`); missing this dropped
every client connection until fixed.

## Credential lifecycle

`bin/vault-provision` is the only vault-reading operator path. It resolves the
configured 1Password or Bitwarden provider, reads only the three managed runtime
fields, and writes each value to a distinct root-owned mode-`0600` credential
file. `bin/agent-secret-install` installs the matching root-owned policy and
service definition.

The provisioner snapshots the selected Node runtime into a root-owned,
non-writable service runtime and pins exact npm MCP package versions. This
prevents the daily user or a package manager from replacing an upstream
executable after provisioning.

`.env` contains non-secret settings only. `zsh/core.zsh`, `bin/cc-env-exec`,
and `bin/dots` clear the retired credential names before launching a child.
They also remove the obsolete
`$XDG_CACHE_HOME/dotfiles/secrets.env` file.

`bws -o env` output quotes values. The legacy shell-sourcing flow stripped
those quotes for free; the broker path reads the raw bytes, so
`vault_secret_value` must strip the matched surrounding quote pair itself or
every credential file ends up quote-wrapped and rejected by the upstream API.

## Operator workflow

1. Install packages with `dots sync`. Put the three provider API keys in the
   selected vault source.
2. Run `bin/vault-provision --request-user <daily-user> --operator-user
   <separate-operator>` from an authenticated operator session, as the user and
   not under `sudo` — the script sudos internally, and readiness needs the
   user's own Keychain session. A `sudo`'d run also leaves a root-owned
   `~/.cache/dotfiles/vault-resolution.lock` that blocks later user runs.
   `DOTFILES_DIR` resolves script-relative rather than from the environment, so
   an inherited `DOTFILES_DIR` pointing at another clone can no longer anchor
   the install elsewhere. Reprovisioning replaces the root-owned snapshots and
   restarts every Linux or macOS broker.
3. When an agent receives a pending write, inspect it as the operator with
   `/usr/local/libexec/dotfiles/agent-secretctl --consumer <name> pending`.
4. Approve only the matching request with
   `/usr/local/libexec/dotfiles/agent-secretctl --consumer <name> approve
   --nonce <nonce>`. Any argument change, replay, or 60-second expiry fails
   closed.

## MCP enforcement

The broker exposes only policy-listed tools from `tools/list`. A read call is
forwarded without interaction. A write call first returns a pending nonce and
canonical argument digest; it is forwarded only after `agent-secretctl` submits
an approval matching consumer, tool, canonical arguments, nonce, and expiry.
Approvals expire after 60 seconds and are consumed once.

The broker also applies a default-deny method allowlist: only `initialize`, `notifications/initialized`, `ping`, `tools/list`, and `tools/call` are forwarded; unlisted JSON-RPC methods receive `-32601` before any upstream process starts.[^1]

The upstream process receives a fresh minimal environment containing only
`HOME`, `PATH`, `NO_COLOR`, and that consumer's one credential variable.
Responses and errors are recursively redacted before they cross the request
socket.

Unknown tools, changed arguments, missing nonces, expired approvals, replayed
approvals, unsafe policy files, and user-writable upstream executables all fail
closed.

## Managed configuration surfaces

The fixed proxy command is canonical in `agents/mcp/registry.yaml` and is
mirrored by `profiles/*/profile.yaml`,
`chezmoi/.chezmoidata/claude.yaml`,
`chezmoi/dot_omp/private_agent/mcp.json`, and
`chezmoi/private_dot_copilot/mcp-config.json.tmpl`. No managed entry has an
`env` or `envFile` credential delivery channel.

See [[agent-secret-isolation-001]], [[agent-secret-isolation-002]], and
[[agent-secret-isolation-003]] for the accepted identity, firewall, and approval
decisions. See [[macos-agent-secret-socket-directory]] for the macOS-only
socket-directory recreation the broker's launchd template needs.

[[../operations/bitwarden-secrets-manager]] is the provider-side runbook for the
Bitwarden path: exact Secret names, machine-account permission, the temporary
root-shell access token, and key rotation.

[^1]: scripts/agent-secret-broker.py:30, 673-684

### Vaudeville credential-file references

Vaudeville uses a separate credential-file path, not the managed MCP brokers.
Its shared config selects `typesafe:jev-1.13` with `base_url: https://openrouter.ai/api`.
The TypeSafe adapter sends decision requests through OpenRouter.
The explicit endpoint avoids dependence on a shell-level `TYPESAFE_BASE_URL` setting.[^vaudeville-config]
Both configured providers name `key_file_env: VAUDEVILLE_API_KEY_FILE`.
Both settings loaders export that variable as a nonsecret, literal path.
They do not open the key file or export its contents.[^vaudeville-loaders]

Jev handles bounded decision rules, not rewriting or free-form reasons.
The retained `openrouter` provider permits explicit text-model overrides such as `openrouter:anthropic/claude-haiku-4.5`.[^vaudeville-config]
Rules that need text generation must select a text model explicitly.

Set the path variable in each machine's untracked `.env` with an absolute path.
Linux and macOS can use different paths without changing the shared config.
The `.env.example` file includes examples for both platforms.[^vaudeville-example]
Keep the credential file outside Git with owner-only permissions.
Populate it privately; an empty placeholder does not authenticate requests.
Restart the Vaudeville daemon after changing its inherited path variable.
This endpoint setting requires the Vaudeville revision that supports `ProviderConfig.base_url`; older installations need an update.[^vaudeville-config]

This option keeps credentials out of configuration; it does not isolate them from same-user processes.
The three managed MCP consumers retain their separate system identities.
Vaudeville does not add OpenRouter to `vault-provision` or store a BWS access token.

### Dotfiles-only shadow Stop checks

Leave `dotfilesStopJudgePlugin` unset unless this machine and its OpenRouter account are approved.
The account must be restricted to zero data retention (ZDR).
A package version is not proof: check the active plugin directory and daemon revision first.
Do not enable the rules while an older runner or daemon can see them.
Ordinary Stop rules can send a final reply even without a `stop_judge.projects` entry.[^stop-judge]

After verification, set `dotfilesStopJudgePlugin` under `[data]` in the machine's chezmoi configuration to the absolute path of the verified installation.
Keep the existing `VAUDEVILLE=true` machine gate.
Apply from the canonical dotfiles checkout.
The template approves only `~/Dev/dotfiles` and deploys the three shadow rules there, not under `~/.vaudeville/rules`.
The project uses `openrouter_jev` and the existing credential-file reference.
It does not add a global instruction excerpt or change the default model.
While the project tree is managed, chezmoi owns `~/Dev`, `~/Dev/dotfiles`, and `~/Dev/dotfiles/.vaudeville`.
Each apply resets the modes of those directories to the umask default.[^stop-judge]

To switch off only these checks, remove the local `dotfilesStopJudgePlugin` entry.
Apply only the managed targets: `chezmoi apply --include files,dirs ~/.vaudeville/config ~/Dev/dotfiles/.vaudeville`.
Chezmoi removes the approval, the project receipt, and the three managed rules.
It keeps the project tree managed until the receipt and all three rules are gone.
A later apply thus retries a cleanup that stopped midway.
If chezmoi prompts about a changed rule, or the apply fails, run the same command again with `--force`.
Then confirm that `~/Dev/dotfiles/.vaudeville/rules` holds none of the three rules and that `~/.vaudeville/config` has no `stop_judge` block.
After a complete cleanup, the same command fails with `not managed` for the project path; that result is correct.
Chezmoi owns the receipt name and the three rule file names in that directory on every machine.
While the checks are off, an apply removes a file with one of those names without a prompt, also when a person wrote it.
Do not disable the plugin or delete a rules directory.
An isolated install proves only that install, not the daily runner.[^stop-judge]

[^stop-judge]: `chezmoi/.chezmoitemplates/stop-judge-enabled`, `chezmoi/dot_vaudeville/config.tmpl`, `chezmoi/.chezmoiignore`, `chezmoi/Dev/dotfiles/dot_vaudeville/`, `tests/vaudeville-stop-judge.bats`; Vaudeville `docs/prototypes/stop-judge.md` at `eaff47e`.
[^vaudeville-config]: chezmoi/dot_vaudeville/config.tmpl:1-7; Vaudeville vaudeville/server/user_config.py:30-58 and vaudeville/server/agents/model_resolution.py:90-91,128-137; commands/setup.md.
[^vaudeville-loaders]: bin/lib/vault.sh:42-67; zsh/core.zsh:119-151; tests/cc-env.bats; tests/zsh-config.bats.
[^vaudeville-example]: .env.example:33-39.

_Source: user-selected Jev setup and local configuration · Updated: 2026-10-01 · Supersedes: Haiku default, 2026-10-01_

_Source: [[agents-dir]] · Updated: 2026-12-12 · Supersedes: the standalone MCP installer as a credential cleanup path._
