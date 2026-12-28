# One Claude and Codex sign-in for all menu services

Status: approved 2026-12-28, with Codex and phone sign-in added. Where the additions below differ from the text further down, the additions win.

## Additions

**Codex** works like Claude: `codex login status` for the check, `menu-services codex check|login`, and `needs: ["codex"]`. It has no expiry date, so there is no early warning. Used by whatsapp and en-passant-desk.

**Phone.** The homepage shows both accounts and can sign in:

- Claude: the page shows the link that `claude auth login` prints. Sign in on the phone, then paste the code into the page. The host passes it to the waiting command.
- Codex: the host runs `codex login --device-auth`. The page shows the link and the one-time code to enter there.

Tested on 2026-12-28 with no terminal attached, in throwaway config folders: Claude printed the link and read the code from standard input, and Codex printed its link and code. A complete sign-in is not tested yet.

The sign-in link and codes are kept in memory only, never logged. The homepage is reachable only from this Mac and the tailnet, and the existing Host and Origin checks apply. Anyone who can use the homepage can change which account the Mac uses.

**Icon.** A signed-out account alone does not change the menu bar icon. A module waiting for it does, through its own error state. An account nobody uses stays quiet.

## Why

Modules run `claude -p` on the subscription login. That login expires (the current one on 2027-01-25, about four weeks after sign-in). When it did in December 2026:

- `calibre-import` marked a good book as failed after three attempts.
- `review` logged 196 authentication failures and still showed `ok`.
- The only repair was knowing to run `claude auth login` in a terminal.

## Goal

The host knows whether Claude is signed in, says so before and when it breaks, and signs in from the menu. Every module reacts the same way: keep the work, wait, continue after sign-in.

Not goals: storing tokens, changing how modules prompt Claude or Codex.

## Today

| Module | Language | Calls Claude in | When signed out |
| --- | --- | --- | --- |
| calibre-import | Python | `import_worker.py` | Waits, menu error (new, uncommitted; matches error text) |
| review | Python | `daily_review/common.py` | Raises, shows `ok` |
| voice | Python | `vox/common.py` (near copy of review's) | Raises |
| twitter-sorter | Node | `server/claude.ts` | Raises |
| whatsapp | Node | `src/ai.ts` | Checks `claude auth status`, names the command to run |
| couch-to-coach | Node | `server/src/lib/claudeChat.ts` | Error in chat; uses its own token from `.env` |
| en-passant-desk | Node | `tools/desk/designer.mjs`, `codex.mjs` | Not checked yet |
| unity101-tools | C# | `ClaudeCliService.cs` | Not checked yet |

`lego-chess-dev` does not use Claude. `en-passant-discord` appears not to call it directly; confirm during step 4.

## Approaches

1. **Host owns sign-in; modules ask the host's CLI (chosen).** One implementation in Swift, usable from every language.
2. **A shared library per language.** Three libraries (Python, Node, C#) to version across seven more repositories, for about ten lines of logic each.
3. **A wrapper that replaces `claude`.** Modules would change one word, but Python's timeout kills only the direct child. The real `claude` would keep running and hold the output pipes open.

## Decisions

| Question | Decision | Reason |
| --- | --- | --- |
| CLI login or one long-lived `setup-token`? | CLI login | A new sign-in applies to the next `claude -p`, with no restart and no secret to store. Cost: a sign-in about every four weeks. |
| How does a module know it is signed out? | It runs `menu-services claude check` after a failed call | Error wording has already differed between CLI versions. An exit code does not. |
| What about the failed work? | Stays queued, no attempt spent, retried on the module's own schedule | It is not the item's fault. |
| Does the host restart modules after sign-in? | No | They recheck by themselves. |
| Warn early? | Yes, one notification 3 days before `loginExpiresAt` | Avoids the outage. |
| Billing safety? | Host removes `ANTHROPIC_*`, `CLAUDE_CODE_USE_*` and `CLAUDE_CODE_OAUTH_TOKEN` from the environment modules inherit | Nothing inherited can move a module to API billing or another account. Values set in a manifest still win. |
| couch-to-coach's own token? | Stop reading it | One account path per machine. |
| En Passant night runner's token? | Keep | It is a GitHub runner, not a menu service. |

## Design

### Host

- **Check:** run `claude auth status` at start, every 10 minutes, and when a module reports it needs Claude. Read `loggedIn`, `authMethod` and `loginExpiresAt`. A missing CLI or unreadable output is "unknown", not "signed out".
- **Menu:** one item above "Open Homepage".

  ```text
  Claude: signed in until 25 Jan        > Sign in again…
  Claude: signed out (2 waiting)        > Sign in…
  ```

- **Sign in:** runs `claude auth login`, which opens the browser. Only one at a time, cancelled after 10 minutes, then checks again and notifies the result.
- **Signed out:** one notification per outage.
- **CLI:** `menu-services claude check` exits 0 (signed in), 77 (signed out) or 1 (unknown). `menu-services claude login` does the same as the menu item. Both work when the app is not running.

### Contract (stays version 1: only optional additions)

- `status.json` gains `needs`, an array of strings. `["claude"]` means "work is waiting for Claude sign-in".
- SPEC.md gains a "Using Claude" section with the rule below.

### Module rule

1. Call `claude -p` as today.
2. If it fails, run `menu-services claude check`.
3. On 77: keep the item, spend no attempt, write `needs: ["claude"]` and `state: "error"`, and try again within 60 seconds or on the next user action.
4. On anything else, including a missing `menu-services`: handle the failure as today.

Interactive modules (couch-to-coach, the desk, unity101-tools) show "Claude is signed out: use Menu Services > Claude > Sign in" instead of queueing.

## Steps

1. **Try sign-in from the app.** Confirm that `claude auth login` completes with no terminal attached. If it does not, the menu item opens Terminal with the command. Needs the owner at the Mac for one sign-in.
2. **Host:** check, menu item, login, notifications, CLI, environment cleanup, homepage line, SPEC.md. Tests use a fake `claude`.
3. **calibre-import:** replace the text match with the check. This proves the contract.
4. **Other modules, one commit per repository:** review and voice, then twitter-sorter and whatsapp, then couch-to-coach, en-passant-desk and unity101-tools.
5. **Verify** with a fake signed-out `claude` on `PATH`, so the real login is never touched: each module waits, the menu counts it, and work resumes.

Modules keep working between steps, because rule 4 falls back to today's behaviour.

## Risks

- `claude auth status` may report "signed in" until a call has actually failed to refresh. The check runs after a failure, so modules are covered; the 10-minute check may notice later.
- `loginExpiresAt` may be missing in other CLI versions. Then there is no early warning, and the rest still works.
- Repositories may hold unfinished work. Each is checked before editing.
