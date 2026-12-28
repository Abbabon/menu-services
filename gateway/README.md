# Agent gateway

Lets outside AI agents (Muse, Claude) reach this Mac as an MCP custom connector, signed in through GitHub.
This is the connection test: it offers one tool, `ping`, and touches no module.

The module listens on `127.0.0.1:8710`. Tailscale Funnel makes it public on port 443. Pausing the module in Menu Services
cuts off every agent.

## Set up

1. Run `./install.sh`. It writes `~/.config/menu-services/agent-gateway.toml` with this Mac's address filled in.
2. On GitHub, open Settings > Developer settings > OAuth Apps > New OAuth App.
   - Homepage URL: the `public_url` from the config.
   - Authorization callback URL: the same address followed by `/auth/callback`.
   - Leave "Expire user access tokens" ticked: without it, agents have to sign in again every time their token runs out.
3. Put the client ID, a new client secret and your numeric GitHub user ID in the config. The module starts within 5 seconds.
4. See what uses port 443 now: `tailscale serve status`. Funnel makes the whole port public, so remove any other entry
   first: `tailscale serve --https=443 off`.
5. Publish the gateway: `tailscale funnel --bg --https=443 http://127.0.0.1:8710`. The first time, Tailscale prints a link
   for allowing Funnel on this Mac.
6. In the agent, add a custom connector with the address `<public_url>/mcp`, approve the consent page, sign in to GitHub,
   and ask it to ping Menu Services.

The module's headline shows the last ping and which agent sent it. Take it off the internet with
`tailscale funnel --https=443 off`.

## Who gets in

- Only the GitHub account in `owner_github_id`. Anyone can finish a GitHub login; other accounts get a 401 on every call.
- Each agent has its own client ID, written to the module's log with its callback address.
- Agents renew their sign-in every hour by themselves. To end all sessions at once, revoke the app's user tokens on GitHub.
- Sign-ins are only ever sent to the callback addresses in `CALLBACKS` in `gateway.py` (Claude's and Muse's). A new agent
  needs its address added there. Still approve only a sign-in you started: someone else's Muse uses the same address.
- Before sign-in, requests are capped at 8 KB and at 40 per hour for everyone together (one sign-in uses 4). A flood blocks
  new sign-ins for up to an hour, not agents that are already connected. Restarting the module resets the count.

## Check

```sh
.venv/bin/python test_gateway.py
```

Runs the full sign-in over HTTP against a fake GitHub, with no network access.

## If an agent cannot connect

`~/.local/state/menu-services/agent-gateway/worker.log` has one line per request (method, path, status):

| Last line for the attempt | Meaning |
| --- | --- |
| nothing | The agent never reached the Mac: Funnel is off, or the Mac is asleep. |
| `421` | `public_url` differs from the address the agent used. Fix it and restart the module. |
| `POST /mcp 401` | The agent did not start a sign-in, or it signed in with another account. |
| `registration refused: … callback=…` | The agent's callback address is not in `CALLBACKS`. |
| `GET /authorize 400` | The same, for an agent that does not register (Claude), or the agent's client ID is unknown. |
| `429` | More than 40 sign-in requests in the last hour. |
| `413` | The request was too big: 8 KB for sign-in, 64 KB for `/mcp`. |
| `GET /authorize 302` | You have not finished the consent page. |
| `GET /auth/callback` | GitHub worked, and the agent did not collect its token. |
