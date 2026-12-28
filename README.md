# Menu Services

One macOS menu bar app that hosts any number of personal services. A service is a **module**: a manifest in its own repo that tells the host how to run a long-lived worker. The host supervises the worker, shows its status, and notifies. It knows nothing about what the module does. Writing a module: see [SPEC.md](SPEC.md).

## Install

```sh
./install.sh
```

Builds a release binary, installs `~/Applications/MenuServices.app` (signed with the first valid Apple Development identity, else Apple Distribution, else ad-hoc), links the CLI at `~/.local/bin/menu-services` (put that on `PATH`), and loads a launchd agent that starts the app at login. Re-running is safe. The agent restarts the app after a crash but not after Quit. Log: `~/.local/state/menu-services/app.log`.

Requires macOS 14+ and Swift 6.

## Modules

A module is a file named `<anything>.menu-module.toml` in the module's repo; one repo can ship several. The smallest manifest:

```toml
contract = 1
id = "example"
name = "Example"
run = ["./worker.sh"]
```

The full contract is in [SPEC.md](SPEC.md): [manifest fields](SPEC.md#manifest-fields), [process lifecycle](SPEC.md#process-lifecycle), [environment variables](SPEC.md#environment-variables), the [`status.json` schema](SPEC.md#statusjson), [actions](SPEC.md#actions), [networking and ports](SPEC.md#networking-and-ports) and [migration fields](SPEC.md#migration-fields). A manifest that fails validation is listed in the Manage window with its error and is never started.

## Agent connectors

Modules can let outside AI agents use them, as a custom connector in the agent's own app. The agent runs what a module already does instead of building its own version.

- **Off by default.** A module offers nothing until its author lists specific tools, and an agent sees none until the owner grants them one by one.
- **Only the owner.** An agent connects after the owner signs in and approves it.
- **Fixed choices.** A tool does one thing with declared inputs. There is no general "run this" tool.
- **Nothing irreversible.** Tools should not delete, publish, send or spend, and should keep the old version of what they change.
- **Easy to stop.** Remove one agent's grants, or pause the module to cut off all of them.

To add a connector to a module:

1. Start from what you would ask the agent to do, and offer the fewest tools that cover it.
2. Review everything a tool returns. It leaves your Mac and goes to the agent's provider.
3. Make repeated requests harmless, since agents retry.
4. Try it on a copy of your data, then grant it to one agent and check a real call.

How to declare a tool is in [SPEC.md](SPEC.md#tools).

## Tailnet

The host publishes a module's port on the Tailscale tailnet over HTTPS with `tailscale serve --bg --https=<port> http://127.0.0.1:<port>`. What a module must do is in [SPEC.md](SPEC.md#networking-and-ports); this section covers the host.

- At launch the host first clears the ports of installed modules with tailnet enabled, because tailscaled keeps serve config across host restarts, then serves the ones that run. Ports no installed manifest claims are never touched.
- Every reconcile (3 s) the host reads `tailscale serve status --json` and re-serves any of its entries that went missing, for example after another process ran `serve off`. Only one host runs per `HOME`: a second launch (including `menu-services` with no arguments) exits at once.
- Failures (CLI missing, Tailscale stopped or logged out, HTTPS or Serve not enabled for the tailnet) never stop the worker. They go to `worker.log` as `menu-services: tailnet: ...` and show in the module's submenu. A failed serve is retried on every reconcile, backing off from 10 s doubling to 300 s; Restart retries at once. Enabling HTTPS is a one-time step in the Tailscale admin console (DNS, HTTPS Certificates); the error text includes the link Tailscale prints.
- The CLI is looked up on `PATH`, then `/usr/local/bin/tailscale`, `/opt/homebrew/bin/tailscale`, `/Applications/Tailscale.app/Contents/MacOS/Tailscale`.

## Homepage

The host serves a phone-first page at `https://<MagicDNS name>:8700/` (also `http://127.0.0.1:8700/` on the Mac). It lists every installed module with live health and the same controls as the menu bar. Installing a manifest adds a row. How manifest and status fields appear, and how links are rewritten for the phone, is in [SPEC.md](SPEC.md#links-on-the-homepage).

The page uses a JSON API on the same port: `GET /api/state`, `GET /icon/<id>`, and `POST /api/modules/<id>/{pause,resume,restart}` and `POST /api/modules/<id>/actions/<index>`. POSTs need `Content-Type: application/json` and the page's own Origin, and only installed ids and in-range `signal`/`exec` indexes are accepted. An action tap sends `{"title": "<action title>"}`; if it does not match the manifest's action at that index (the manifest changed while the page was open), the host answers 409 and nothing runs. A phone tap goes through the same code as the menu bar.

The Claude and Codex cards show whether each CLI is signed in and which modules are waiting for it. Sign in from any device: Claude opens a link and asks for the code it gives you, Codex shows a one-time code to enter on its page. The API is `POST /api/accounts/<claude|codex>/{login,code,cancel}`. The host runs the CLI's own login on this Mac and stores no credential. Modules follow the rule in [SPEC.md](SPEC.md#using-claude-or-codex).

## CLI (for agents)

The app binary is also the CLI when given arguments. The CLI only edits files; the running app watches them and starts or stops modules.

```
menu-services list [--json]            # installed + available; --json: [{id,name,file,installed,error?}]
menu-services install <manifest|dir>   # dir: install every manifest found under it
menu-services remove <id>
menu-services sources add <dir>        # register a folder to search for manifests
menu-services sources remove <dir>
menu-services sources list
menu-services scan                     # print manifests found in source folders
menu-services pause|resume <id>        # same as the menu/homepage control (needs the host running; else sets the saved flag)
menu-services claude|codex check       # exit 0 signed in, 77 signed out, 1 cannot tell
menu-services claude|codex login [--device]
menu-services export [out.zip] [ids...] [--except a,b] [--force] [--skip-keychain]
menu-services import <zip> [ids...] [--except a,b] [--skip-setup] [--skip-keychain]
```

Errors go to stderr with exit code 1. Installing a module symlinks its manifest into `~/.config/menu-services/modules/`. Source folders are listed in `~/.config/menu-services/sources.txt`. Folder search is recursive and skips `.git`, `node_modules`, `.venv`, `.build`, `dist`, hidden directories, and symlinked directories.

All paths derive from `HOME`.

## Moving to another Mac

`menu-services export` writes one zip (default `~/menu-services-export-<date>.zip`, mode 0600) holding everything outside git: each selected module's [`migrate` paths](SPEC.md#migration-fields), host state dir, Keychain items (as plain files, so treat the zip as a secret), a `git bundle` of this repo's HEAD only when it has no `origin` remote (otherwise `MIGRATION.md` clones from origin), the selected modules' assigned ports, and `MIGRATION.md` with the prerequisites and steps for the new Mac. Select modules with positional ids and/or `--except id,...`; no selection means all installed.

- It refuses if a selected module's repo has uncommitted changes to tracked files or unpushed commits (untracked files don't count); `--force` exports anyway and repeats the warnings in `MIGRATION.md`. Commit (and, with an origin, push) this repo first too: the new Mac gets committed work only. `MIGRATION.md` records the exported menu-services commit.
- Only the selected modules are paused (through the host's pause control), so the rest keep running. They stay paused afterwards; `menu-services resume <id>` undoes it. SQLite files are copied with `sqlite3 .backup`.

On the new Mac: `git clone <origin url> ~/repos/menu-services` (or `menu-services.bundle` when there is no remote) `&& cd ~/repos/menu-services && ./install.sh`, then `menu-services import <zip>` (also takes ids / `--except`). Import clones missing repos to the same HOME-relative path (an existing repo is left alone, with a warning if HEAD differs), restores files (a differing existing file or dir is moved to `<name>.pre-import-<timestamp>`; restored files lose group/other access), re-adds Keychain items, runs each `setup`, installs the module and reports per-module failures. It is safe to re-run. Pause flags are not carried.

## Menu and Manage window

The bar icon is tinted by the worst module state (error or stuck, then working, then ok); paused modules do not count. Each module has a submenu with its headline, lines, Open <tailnet URL> (while served) or the tailnet error, links, its actions, then Pause/Resume, Restart and Open Log. Global items: Claude and Codex (state and Sign In…), Open Homepage, Manage Modules…, Fix Permissions…, Quit.

Manage Modules… lists installed modules (state, source, Remove; invalid manifests show their error) and available ones found in source folders (Install). Add Module… picks a single manifest, Add Folder… registers a source folder, and Rescan refreshes.

## Permissions cutover

Workers are children of MenuServices.app, so privacy grants go to the app, not to the old per-service wrappers. When moving a service over, grant Full Disk Access to `~/Applications/MenuServices.app` once (menu: Fix Permissions…), then remove the grant for the old app. Signing with a stable Apple identity keeps the grant across rebuilds.

The app does not appear in System Settings > Privacy & Security > Full Disk Access by itself, and it is installed in the home folder's `Applications`, not `/Applications`. Add it with the **+** button: in the picker press ⌘⇧G and paste `~/Applications/MenuServices.app`. Then restart the module from its submenu, or run:

```sh
launchctl kickstart -k gui/$(id -u)/com.abbabon.menu-services
```

Workers are child processes, so the grant on MenuServices.app covers them.

## Development

```sh
swift test
Tests/cli.sh
Tests/app-smoke.sh
```

`Tests/app-smoke.sh` sets `MENU_TAILNET=off` (the host never runs `tailscale`) and `MENU_HOMEPAGE_PORT=18700` (moves the loopback listener), so it never touches the live tailnet or the real homepage.

`fixtures/testmod` is a sample module whose worker writes status and exits on SIGUSR1 to simulate a crash.
