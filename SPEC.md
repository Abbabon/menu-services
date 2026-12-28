# Menu Services module contract

This file defines what a module must provide for the Menu Services host to run it, and what the host provides in return. It describes contract version 1. A module author can implement it without reading the host's source.

The words MUST, SHOULD and MAY are used in their RFC 2119 sense where a rule affects whether a module works. Everything else is description.

Contents:

- [Scope](#scope)
- [Versioning](#versioning)
- [Files and installation](#files-and-installation)
- [Manifest fields](#manifest-fields)
- [Path and `~` resolution](#path-and--resolution)
- [Process lifecycle](#process-lifecycle)
- [Environment variables](#environment-variables)
- [status.json](#statusjson)
- [Health states](#health-states)
- [Using Claude or Codex](#using-claude-or-codex)
- [Actions](#actions)
- [Networking and ports](#networking-and-ports)
- [Migration fields](#migration-fields)
- [Examples](#examples)
- [Checklist for module authors](#checklist-for-module-authors)

## Scope

The host is a macOS menu bar application (macOS 14 or later). A module is one long-lived worker process described by a TOML manifest in the module's own repository. The host starts the worker, restarts it if it dies, shows the status the worker writes to a file, and exposes the worker's optional HTTP port on the user's Tailscale network. The host does not know what a module does and does not link against module code.

The contract has three parts:

- a manifest file the host reads ([Manifest fields](#manifest-fields));
- environment variables and signals the host gives the worker ([Process lifecycle](#process-lifecycle), [Environment variables](#environment-variables));
- a `status.json` file the worker writes ([status.json](#statusjson)).

Install and usage of the host itself are in the [README](README.md).

## Versioning

A manifest declares `contract = 1`. The host accepts only the integer `1` and marks any other value, or a missing key, as invalid with the error `unknown contract (expected contract = 1)`. There is no minor version.

Changes that keep version 1 valid: new optional manifest fields, new optional `status.json` fields, new environment variables. The host ignores unknown `status.json` fields and unknown manifest keys, and modules MUST ignore unknown environment variables. A manifest SHOULD NOT carry keys this file does not define.

Changes that bump the contract to 2: removing or renaming a field, changing a default, changing the meaning of an existing field, tightening a validation rule that accepts today's valid manifests, or changing the `status.json` location or the heartbeat unit. A host that supports version 2 may keep reading version 1 manifests.

## Files and installation

A manifest is a file whose name ends in `.menu-module.toml`, for example `example.menu-module.toml`. The prefix is free. One repository MAY contain several manifests; each declares its own `id`.

Install with the host's CLI:

```sh
menu-services install <manifest|dir>
```

For a directory, the host installs every manifest found under it. The search is recursive and skips `.git`, `node_modules`, `.venv`, `.build`, `dist`, any directory whose name starts with `.`, and symlinked directories.

`menu-services install <file>` rejects a file whose name does not end in `.menu-module.toml`. Installing creates a symlink `~/.config/menu-services/modules/<id>.menu-module.toml` that points at the manifest. The host reads the manifest through the symlink, so edits in the module's repository apply without reinstalling. Relative paths in the manifest resolve from the real (symlink-resolved) directory of the manifest, not from the link.

The host can also discover manifests in registered source folders (`menu-services sources add <dir>`); such manifests appear as available and are not run until installed.

Installation is refused, and nothing is installed, when:

- two manifests in the same operation declare the same `id` from different files;
- an installed module already uses the `id` from a different file;
- a declared `port` is already declared by another installed module.

A manifest that fails validation after installation is listed with its error and is never started. Of two installed manifests with the same `id` or the same declared `port`, the first (sorted by link file name) is valid and the second is not.

Remove with `menu-services remove <id>`. Removal deletes the symlink only; the host stops the worker.

## Manifest fields

The file is TOML. Types are TOML types. "Required" means the manifest is invalid without the field.

| Field | Type | Required | Default | Rules |
| --- | --- | --- | --- | --- |
| `contract` | integer | yes | none | MUST be `1`. |
| `id` | string | yes | none | Matches `^[a-z0-9-]+$`. Unique among installed modules. Names the state directory and the `MENU_MODULE_ID` variable. Never change it after release: it keys pause state, notification history and port assignment. |
| `name` | string | yes | none | Non-empty. Shown in the menu bar and homepage. |
| `icon` | string | no | `gearshape` | An SF Symbol name. |
| `run` | array of strings | yes | none | Non-empty argv of the worker. See [Path and `~` resolution](#path-and--resolution). |
| `cwd` | string | no | `.` | Working directory of the worker and of `exec` actions. Relative to the manifest's real directory. `~` expands. |
| `env` | table | no | empty | Variables merged over the host's environment; manifest values win. Values MAY be strings, integers, floats or booleans (stored as their string form); any other type is invalid. `~` expands in string values and in each `:`-separated segment. |
| `stale_after_sec` | number | no | `120` | Greater than 0; integer or float. Heartbeat age after which a running worker counts as stuck. See [Health states](#health-states). |
| `port` | integer | no | none | 1 to 65535, and not 8700. Unique among installed modules. The loopback port the worker serves. See [Networking and ports](#networking-and-ports). |
| `tailnet` | boolean | no | `true` | `false` keeps the port off the tailnet. |
| `homepage_open` | boolean | no | `true` | `false` hides the homepage's Open button for this module. |
| `actions` | array of tables | no | empty | See [Actions](#actions). |
| `migrate` | array of strings | no | empty | See [Migration fields](#migration-fields). |
| `migrate_exclude` | array of strings | no | empty | See [Migration fields](#migration-fields). |
| `keychain` | array of strings | no | empty | See [Migration fields](#migration-fields). |
| `setup` | array of strings | no | none | Non-empty if present. See [Migration fields](#migration-fields). |
| `migrate_notes` | array of strings | no | empty | See [Migration fields](#migration-fields). |

Arrays declared as string arrays MUST contain only strings; a mixed array is invalid. A field with the wrong type is invalid and the error names the field.

## Path and `~` resolution

`~` expands to the user's home directory (`HOME`) when it is the whole value or starts a value as `~/`. It does not expand `~user`, and does not expand in the middle of a string. Expansion applies to every element of `run`, `exec` and `setup`, to `cwd`, to `env` string values, to `open` actions, and to `migrate` entries. In `env`, a value is split on `:` and each segment is expanded on its own, so `PATH = "~/.local/bin:/usr/bin"` works.

Manifests SHOULD use `~` instead of absolute home paths so they work on any account.

The first element of an argv (`run`, `setup`, `exec`) is resolved like this, after `~` expansion:

- if it contains no `/`, the host runs it through `/usr/bin/env`, which searches the worker's `PATH`;
- if it starts with `/`, it is used as is;
- otherwise (contains `/`, is relative) it is resolved from the manifest's real directory, for example `.venv/bin/example` or `./run.sh`.

Other argv elements are passed unchanged, apart from `~` expansion. They are not resolved against any directory. The worker's working directory is `cwd`, which can differ from the manifest directory.

## Process lifecycle

Start. The host launches `run` as a direct child process. Privacy grants such as Full Disk Access therefore belong to the host application. Standard input is `/dev/null`. Standard output and standard error are appended to `~/.local/state/menu-services/<id>/worker.log`. The state directory is created before launch, and a `status.json` left by an earlier run is deleted.

Environment. The worker inherits the host's environment, merged with `env`, plus the variables in [Environment variables](#environment-variables). When the host runs under launchd its `PATH` is minimal (`/usr/bin:/bin` and similar). A module that needs Homebrew, nvm or other tools MUST set `env.PATH` explicitly.

Process group. The worker leads its own process group. Stop, pause, restart and host quit signal the whole group, so children the worker spawned receive the signal too.

Crash restart. If the worker exits for any reason other than a host-initiated stop, the host restarts it after 10 seconds. The delay is fixed; there is no backoff and no restart limit. A launch that fails (for example a missing executable) is logged to `worker.log` as `menu-services: cannot start ...` and retried on the same schedule. A worker that exits at once is therefore relaunched every 10 seconds.

Stop. The host sends `SIGTERM` to the process group, then `SIGKILL` to the group after 10 seconds if the worker is still alive. On host quit the host waits up to 10 seconds, then kills.

Pause. Pause stops the worker as above and keeps it stopped. Resume starts it. The pause flag is stored per `id` and survives host restarts. A paused module does not count towards the menu bar's overall state and is removed from the tailnet.

Restart. Restart stops the worker (same signals) and starts it again immediately, without the 10-second delay.

Manifest change. When an installed manifest changes on disk, the host restarts the worker with the new manifest.

Parent death. If the host is killed, the worker does not receive a signal. A worker MUST poll its parent process and exit when the parent changes. In Python compare `os.getppid()` with its starting value; in Node, `process.ppid` becomes `1` once the parent is gone, so check it on a timer.

Worker log. `worker.log` is trimmed to its last 5 MB when the worker starts and about once a minute while it runs, in place, so the worker's open output handle stays valid. The file can exceed 5 MB briefly between checks, and output written during a trim may be lost; a worker SHOULD still keep its output modest. The host appends its own lines prefixed `menu-services:` (tailnet errors, unreadable status).

Signals sent by actions go to the worker process only, not the group. See [Actions](#actions).

## Environment variables

The host sets these for the worker and for `exec` actions.

| Variable | Value |
| --- | --- |
| `MENU_MODULE_ID` | The module's `id`. |
| `MENU_STATUS_FILE` | Absolute path of `status.json`: `~/.local/state/menu-services/<id>/status.json`. The directory exists before launch. |
| `MENU_PORT` | The manifest's `port`, or else a port the host assigned from 8800-8899. Always set for installed modules. |
| `MENU_TAILNET_URL` | `https://<MagicDNS name of this Mac>:<port>`. Set only when `tailnet` is not `false`, a port exists, and Tailscale is up when the worker starts. Unset otherwise. |

The host removes any `MENU_PORT` or `MENU_TAILNET_URL` it inherited itself, so a stale value never reaches a worker.

If Tailscale comes up after the worker started and the port is then served, the host restarts the worker once so that it receives `MENU_TAILNET_URL`. A worker that needs the URL SHOULD read it at startup and tolerate its absence.

Read the port as `MENU_PORT` with your own default as the fallback, so the module also runs outside the host.

## status.json

The worker writes the file named by `MENU_STATUS_FILE`. The host polls it every 3 seconds.

Write the file atomically: write a temporary file in the same directory, then rename it over `status.json`. A reader that sees a half-written file treats it as missing.

The worker MUST refresh `heartbeat` at least every `stale_after_sec / 2` seconds, even when nothing else changes.

### Schema

| Field | Type | Required | Rules |
| --- | --- | --- | --- |
| `heartbeat` | number | yes | Unix epoch in seconds; fractions allowed. JavaScript `Date.now()` is milliseconds: write `Date.now() / 1000`. |
| `state` | string | yes | `ok`, `working` or `error`. Any other string is treated as `ok`. |
| `headline` | string | no | One line shown under the module name. Keep it short; it is a single line on a phone. |
| `lines` | array of strings | no | Extra detail lines, shown in the module's submenu and in the expanded homepage row. |
| `links` | array of objects | no | Each `{"title": string, "url": string}`; both keys are required (an entry missing one is dropped). Shown in the submenu and the homepage. |
| `notify` | array of objects | no | Notifications. Each `{"id": string, "title": string, "body"?: string, "url"?: string}`. |
| `needs` | array of strings | no | Accounts the module is waiting for: `claude`, `codex`. See [Using Claude or Codex](#using-claude-or-codex). |

Unknown fields are ignored. A wrongly typed top-level field makes the whole file unreadable: the host treats it as absent and writes `menu-services: status.json unreadable: <error>` to `worker.log` once per distinct error. An invalid entry inside `links` or `notify` (for example a link without `title` or `url`) is dropped on its own; the rest of the status is used, and the host writes `menu-services: status.json: dropped invalid entries: ...` to `worker.log` once per distinct message.

### Notifications

Each entry in `notify` becomes a macOS notification the first time its `id` is seen for the module. The host remembers the last 200 ids per module. Keep an `id` stable for the same event (for example `review-2026-10-13`) and the entry can stay in the file without repeating. Clicking the notification opens `url` if present. Reusing an `id` that is still in the last 200 suppresses the notification.

`url` and link URLs are either a string with a URL scheme, or a path starting with `/` or `~`.

### Example

```json
{
  "heartbeat": 1760000000,
  "state": "ok",
  "headline": "Last sync: 12 items · 2h ago",
  "lines": ["queue 0 · failed 1"],
  "links": [{"title": "Open dashboard", "url": "http://127.0.0.1:8791/"}],
  "notify": [
    {"id": "report-2026-10-13", "title": "Daily report", "body": "5 items waiting", "url": "https://example.com/report"}
  ]
}
```

## Health states

The host derives one health state per module from process, pause flag and `status.json`.

| State | Condition |
| --- | --- |
| paused | The pause flag is set. |
| stopped | Not paused, not wanted, not running (for example after the module was stopped by the host). |
| error | The process is not running (it exited and awaits restart), or `state` is `error`. |
| starting | Running, no readable `status.json`, and less than `stale_after_sec` since launch. |
| stuck | Running and either `status.json` is missing or unreadable for `stale_after_sec` since launch, or `now - heartbeat` exceeds `stale_after_sec`. |
| working | Running, fresh heartbeat, `state` is `working`. |
| ok | Running, fresh heartbeat, `state` is `ok` (or any unrecognised value). |

The menu bar icon shows the worst state across modules in the order error, stuck, working, ok; the homepage sorts stuck and error modules first. Paused and stopped modules are excluded from the overall state.

A worker that is slow to produce its first status SHOULD write one early, with `state` `working`, so it is not reported as stuck.

## Using Claude or Codex

A module that runs `claude` or `codex` uses the login saved by that CLI. The host checks the login, warns before it expires, and signs in from the menu or the homepage. A module MUST NOT start a sign-in itself or keep its own token.

When a call fails, ask the host whether the account is the reason. Do not match error text, which changes between CLI versions:

```sh
~/.local/bin/menu-services claude check   # or: codex check
```

| Exit code | Meaning | What the module does |
| --- | --- | --- |
| 77 | Signed out | Keep the item and spend no attempt. Write `"needs": ["claude"]` and `"state": "error"`. Try again on the normal schedule, at most 10 minutes later, or on the next user action. Remove `needs` once a call succeeds. |
| 0, 1, or the command is missing | Not a sign-in problem, or unknown | Handle the failure as usual. |

An interactive module shows "Claude is signed out. Sign in from Menu Services." instead of queueing.

A new sign-in applies to the next call. No restart is needed. The host removes `ANTHROPIC_*`, `CLAUDE_CODE_USE_*`, `CLAUDE_CODE_OAUTH_TOKEN`, `CODEX_API_KEY` and `CODEX_ACCESS_TOKEN` from the environment a module inherits, so a stray variable cannot change the account or the billing. Values in the manifest's `env` still apply.

## Actions

Actions are buttons in the module's menu bar submenu and on the homepage. They are declared as `[[actions]]` tables. Each has a required `title` (string) and exactly one of `signal`, `exec` and `open`. Zero or more than one is invalid. Array order is preserved; the homepage addresses an action by its index.

| Key | Type | Behaviour |
| --- | --- | --- |
| `signal` | string | Sends the signal to the worker process (its pid, not the process group). One of `USR1`, `USR2`, `HUP`, `INFO`, `TERM`, `INT`. Any other name is invalid. Does nothing if the worker is not running. The host records the action as `ok` as soon as the signal is sent. |
| `exec` | array of strings | Runs a one-shot command, detached and unsupervised. Non-empty argv, resolved as in [Path and `~` resolution](#path-and--resolution). It runs with the same `cwd`, `env`, `MENU_*` variables as the worker. Standard input and output are discarded. A non-zero exit raises a notification titled `<name>: <action title> failed` whose body is the last line of standard error, or `exit status N`. There is no timeout. |
| `open` | string | Opens a URL (any string with a scheme) or a file path (starting with `/` or `~`, with `~` expanded) on the Mac with the default application. |

Homepage behaviour. `signal` and `exec` actions can be triggered from the phone; they run on the Mac and are one tap each. Authors SHOULD NOT expose destructive operations this way. `open` actions are shown on the phone only if the URL is reachable from there; see [Networking and ports](#networking-and-ports). The homepage refuses `signal` and `exec` actions while the module is paused.

## Tools

Optional `[[tools]]` tables offer parts of a module to outside AI agents through the [agent gateway](gateway/README.md). The host ignores them. A module without them offers nothing, and an agent sees a tool only after the user grants it.

| Key | Type | Required | Meaning |
| --- | --- | --- | --- |
| `name` | string | yes | The agent sees `<module id>_<name>`: letters, digits, `_` and `-`, 64 characters at most. |
| `description` | string | yes | Written for the agent: what it does, and what to ask or check first. |
| `effect` | string | yes | `read` or `write`. Passed on as a hint so the agent's app can ask the user first. |
| `http` | string | yes | One fixed method and path on the module's own declared `port`, such as `POST /api/workouts`. `GET`, `POST`, `PUT` or `PATCH`. |
| `args` | table | no | JSON Schema per input. Sent as the JSON body, or as the query for `GET`. Any other input is refused before the module is called. |
| `required` | array of strings | no | Inputs that must be present. |

- The module MUST still validate its inputs. The header `x-menu-agent` names the agent (`muse`, `claude`).
- Answer within 60 seconds and 64 KB; longer results are cut. An error is a status of 300 or more with a JSON body `{"error": "..."}`; the agent sees the text.
- Do not offer anything that deletes, publishes, sends or spends. Keep the old version of anything a tool overwrites.
- An invalid entry disables that tool only. The gateway names it in its status and log.

## Networking and ports

A module that serves HTTP declares a `port` and reads `MENU_PORT`. A module that serves nothing needs no port.

Port assignment:

- Port 8700 is reserved for the host's homepage; declaring it is invalid.
- A declared `port` is used as given. Two installed modules cannot declare the same port.
- A module without `port` gets a port from 8800-8899: its saved assignment if still free, otherwise the lowest free port. The host stores the assignment, so it is stable across restarts and relaunches. The worker learns it only through `MENU_PORT`.
- A fixed `port` keeps bookmarks and documentation stable. A module that serves a web page SHOULD declare one.

Binding. The worker MUST bind `127.0.0.1` only, not `0.0.0.0` and not a LAN address. The host handles remote access.

Tailnet exposure. When `tailnet` is not `false`, the host publishes the port on the Tailscale tailnet over HTTPS with `tailscale serve --bg --https=<port> http://127.0.0.1:<port>`. The tailnet port equals the local port.

- A port is served while the module is installed, not paused, and something accepts TCP connections on `127.0.0.1:<port>`. It is removed on pause, uninstall and host quit. Crash restarts and Restart leave it in place.
- A module without a declared port is served on its assigned port the same way, but only once something listens on it.
- The host re-serves its entries if another process removes them, and retries failures with a delay that grows from 10 to 300 seconds. A tailnet failure never stops the worker; it is logged to `worker.log` as `menu-services: tailnet: ...`.
- Enabling HTTPS certificates for the tailnet is a one-time step in the Tailscale admin console.

Host header checks. `tailscale serve` forwards the tailnet Host header unchanged. A worker that checks Host or Origin (SHOULD, as protection against DNS rebinding and cross-site requests) MUST accept:

- Host `127.0.0.1:<port>` and `localhost:<port>`;
- the host and the hostname of `MENU_TAILNET_URL`, when set;
- for POST, the Origin `http://127.0.0.1:<port>`, `http://localhost:<port>` and the origin of `MENU_TAILNET_URL`.

```js
const PORT = Number(process.env.MENU_PORT ?? 5173)  // your fixed port as the fallback
const t = process.env.MENU_TAILNET_URL && new URL(process.env.MENU_TAILNET_URL)
const hosts = [`127.0.0.1:${PORT}`, `localhost:${PORT}`, ...(t ? [t.host, t.hostname] : [])]
const origins = [`http://127.0.0.1:${PORT}`, `http://localhost:${PORT}`, ...(t ? [t.origin] : [])]
// reject any request whose Host (and, for POST, Origin) is not in these lists
```

Homepage Open button. The host's homepage shows an Open button to the module's tailnet URL while the module is served. Set `homepage_open = false` for a port that serves only an API. The port is still served and links to it still work.

### Links on the homepage

The homepage is viewed from a phone, so it rewrites or hides `links` entries and `open` actions:

- A `http://127.0.0.1:<port>/...` or `http://localhost:<port>/...` URL on the module's own port is rewritten to its tailnet URL, keeping path, query and fragment. While the module is not served, the link is hidden.
- Loopback URLs on any other port, links with `file://`, `javascript:`, `data:` or `vbscript:` schemes, paths such as `/...` or `~/...`, and URLs whose host contains `%` or non-ASCII characters are hidden.
- Other URLs (public `https://`, app schemes such as `obsidian://`) are shown unchanged.

Links to your own page SHOULD therefore be written as `http://127.0.0.1:<port>/...`. A link to a file in a notes app SHOULD use that app's URL scheme with a name relative to the app's data, not an absolute path that does not exist on the phone.

## Migration fields

These optional fields let `menu-services export` and `menu-services import` move a module, with its data, to another Mac. A module that has no files outside its repository can omit all of them.

| Field | Meaning |
| --- | --- |
| `migrate` | Files or directories that must travel. A relative entry resolves from the manifest's real directory; `~/` resolves under `HOME`. Every entry MUST resolve to a path inside `HOME` (the home directory itself is not allowed), or the manifest is invalid. Missing paths are skipped with a warning at export. |
| `migrate_exclude` | rsync-style name patterns (for example `cache-*`) skipped inside `migrate` directories and inside the module's state directory. Applies to every `migrate` entry of the module. |
| `keychain` | `"service/account"` generic-password Keychain items to carry. Split at the first `/`; both parts MUST be non-empty. |
| `setup` | argv run on import, in the manifest's directory, to rebuild dependencies (for example `["./install.sh"]`). Non-empty; resolved like `run`. |
| `migrate_notes` | Free-text prerequisites and post-move steps for a person (for example "sign in to X", "grant Full Disk Access"). The generated `MIGRATION.md` lists them under the module. Not interpreted by the host. |

The module's host state directory `~/.local/state/menu-services/<id>/` always travels, except `status.json` and `worker.log`. A module MUST NOT list it in `migrate`.

How export and import use them:

- Export copies each `migrate` path and the state directory into one zip (mode 0600). SQLite files (`.sqlite`, `.sqlite3`, `.db`) are copied with `sqlite3 .backup`, and `-wal` and `-shm` files are skipped, so a database is consistent. Keychain secrets are written to the zip as plain files; treat the zip as a secret.
- Export records the module's git repository (path relative to `HOME`, remote, branch, commit) and refuses when the repository has uncommitted changes to tracked files, unpushed commits, or no remote, unless `--force` is given.
- Import clones a missing repository to the same `HOME`-relative path, restores the files, adds the Keychain items, runs `setup` (unless `--skip-setup`), and installs the manifest. An existing differing file or directory is first moved to `<name>.pre-import-<timestamp>`. Restored files lose group and other access.
- Import restores files before running `setup`, so an install script can find its config and only write it when missing.
- A module with no declared `port` keeps its assigned port across the move.

The module's repository SHOULD be a git repository inside `HOME` with a remote, so export and import can clone it.

## Examples

### Minimal

```toml
contract = 1
id = "example"
name = "Example"
run = ["./worker.sh"]
```

### Full

```toml
contract = 1
id = "example"
name = "Example Service"
icon = "waveform"                          # SF Symbol
run = [".venv/bin/example", "serve"]       # resolved from this file's directory
cwd = "."
env = { PATH = "~/.local/bin:/opt/homebrew/bin:/usr/bin:/bin", EXAMPLE_MODE = "prod" }
stale_after_sec = 120
port = 8791                                # serves HTTP on 127.0.0.1:8791
tailnet = true
homepage_open = true

migrate = [".env", "data/token.json", "~/.config/example"]
migrate_exclude = ["cache-*"]
keychain = ["com.example.app/token-account"]
setup = ["./install.sh"]
migrate_notes = ["Sign in to the example CLI on the new Mac."]

[[actions]]
title = "Process now"
signal = "USR1"

[[actions]]
title = "Retry failed"
exec = [".venv/bin/example", "retry", "--all-failed"]

[[actions]]
title = "Open config"
open = "~/.config/example/config.toml"
```

In TOML, top-level keys such as `migrate` MUST appear before the first `[[actions]]` table.

## Checklist for module authors

1. Name the file `<anything>.menu-module.toml` and set `contract = 1`, a stable `id` and a `name`.
2. Use `~` and manifest-relative paths; commit nothing that contains an absolute home path.
3. Set `env.PATH` if the worker needs tools outside `/usr/bin:/bin`.
4. Read `MENU_STATUS_FILE`, `MENU_PORT` and `MENU_TAILNET_URL` from the environment with defaults for running outside the host.
5. Write `status.json` atomically, with `heartbeat` in seconds, at least every `stale_after_sec / 2`.
6. Write a first status soon after start so the module is not reported stuck.
7. Exit when the parent process changes.
8. Bind `127.0.0.1` only and check Host (and Origin on POST) as described above.
9. Write links to your own page as `http://127.0.0.1:<port>/...`; avoid paths that exist only on the Mac.
10. Keep `signal` and `exec` actions safe to trigger from a phone.
11. List files outside the repository in `migrate`, secrets in `keychain`, and dependency setup in `setup`; keep the repository in `HOME` with a pushed remote.
12. Run `menu-services install <dir>` and confirm `menu-services list` shows the module as installed without an error.
