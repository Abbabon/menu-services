"""Agent gateway: lets outside AI agents reach this Mac as an MCP custom connector, signed in through GitHub.

This is the connection test: one `ping` tool, no modules. Runs as a Menu Services module on 127.0.0.1:$MENU_PORT;
Tailscale Funnel makes it public. Any GitHub account can finish the login, so `Auth` turns away everyone but the owner.
"""
import base64, hashlib, json, os, sys, threading, time, tomllib
from pathlib import Path
from urllib.parse import urlsplit

STATUS = Path(os.environ.get("MENU_STATUS_FILE") or Path.home() / ".local/state/menu-services/agent-gateway/status.json")
CONFIG = Path(os.environ.get("AGENT_GATEWAY_CONFIG") or Path.home() / ".config/menu-services/agent-gateway.toml")
os.environ.setdefault("FASTMCP_HOME", str(STATUS.parent / "fastmcp"))  # sign-ins (encrypted); read when fastmcp is imported

from fastmcp import FastMCP
from fastmcp.server.auth.providers.github import GitHubProvider
from fastmcp.server.dependencies import get_access_token

DAY = 86400
# The only places a sign-in may be sent. Agent names can be faked, these can't: a new agent needs its own line here.
CALLBACKS = ["https://claude.ai/api/mcp/auth_callback", "https://agent.meta.ai/api/hatch/oauth/callback"]
MAX_BODY, MAX_SIGN_IN_BODY = 64 * 1024, 8 * 1024
# Anyone may call these before signing in, and each call is stored on disk. One sign-in makes 4 of them.
SIGN_IN_PATHS, SIGN_INS = ("/register", "/authorize", "/consent"), 40   # requests per hour, everyone together
recent = []   # ponytail: shared by all callers, so a flood blocks new sign-ins (not connected agents); limit per IP if that happens
# A second press on Allow Access would cancel the hand-off back to the agent.
ONE_PRESS = """document.getElementById('consentForm').addEventListener('submit',function(e){if(this.sent)e.preventDefault();this.sent=1;this.style.opacity=.4});addEventListener('pageshow',function(e){if(e.persisted)location.reload()})"""
CSP = ("default-src 'none'; style-src 'unsafe-inline'; img-src https: data:; base-uri 'none'; "
       f"script-src 'sha256-{base64.b64encode(hashlib.sha256(ONE_PRESS.encode()).digest()).decode()}'")
status = {"state": "working", "headline": "starting", "lines": []}


def log(msg):
    print(time.strftime("%F %T"), msg, file=sys.stderr, flush=True)


def clean(s):
    """Agent names come from whoever registers: keep them to one short printable line."""
    return "".join(c for c in str(s or "unnamed") if c.isprintable())[:60]


class ConfigError(Exception): pass


def load_config(path=CONFIG):
    try: c = tomllib.loads(path.read_text())
    except FileNotFoundError: raise ConfigError(f"no config at {path.name}; run install.sh")
    except tomllib.TOMLDecodeError as e: raise ConfigError(f"{path.name}: {e}")
    for k in ("public_url", "github_client_id", "github_client_secret"):
        if not isinstance(c.get(k), str) or not c[k].strip(): raise ConfigError(f"set {k} in {path.name}")
        c[k] = c[k].strip()
    if type(c.get("owner_github_id")) is not int: raise ConfigError(f"set owner_github_id (a number) in {path.name}")
    u = urlsplit(c["public_url"])
    if u.scheme != "https" or not u.hostname or u.path not in ("", "/") or u.query:
        raise ConfigError("public_url must look like https://name.example.ts.net")
    c["public_url"] = f"https://{u.netloc}"
    return c


class Auth(GitHubProvider):
    """GitHub login limited to one user. Adds the agent's identity: stock tokens only say which GitHub user signed in."""
    def __init__(self, *, owner, **kw):
        super().__init__(**kw)
        self.owner = str(owner)

    async def authorize(self, client, params):
        log(f"sign-in started: {clean(client.client_name)} client={clean(client.client_id)} callback={clean(params.redirect_uri)}")
        return await super().authorize(client, params)

    async def register_client(self, client_info):
        try: await super().register_client(client_info)
        except Exception:
            log(f"registration refused: {clean(client_info.client_name)} callback={clean((client_info.redirect_uris or [''])[0])}")
            raise

    async def _show_consent_page(self, request):   # private in FastMCP, which is pinned; the self-check covers it
        r = await super()._show_consent_page(request)
        if r.status_code == 200:
            r.body = r.body.replace(b"</form>", f"</form><script>{ONE_PRESS}</script>".encode())
            r.headers["content-length"] = str(len(r.body))
        return r

    async def load_access_token(self, token):
        t = await super().load_access_token(token)
        if t is None: return None
        if t.claims.get("sub") != self.owner:
            log("refused: signed in with another GitHub account")
            return None
        cid = self.jwt_issuer.verify_token(token)["client_id"]
        client = await self.get_client(cid)
        t = t.model_copy(deep=True)     # the original is cached per GitHub token and may be shared
        t.claims.update(agent_id=cid, agent=clean(client and client.client_name))
        return t


class Gate:
    """Outermost layer: refuses oversized requests and sign-in floods before anything is stored, and logs each request.
    Method, path and status only: query strings carry login codes."""
    def __init__(self, app): self.app = app
    async def __call__(self, scope, receive, send):
        if scope["type"] != "http": return await self.app(scope, receive, send)
        path = scope["path"]
        async def logged(m):
            if m["type"] == "http.response.start": log(f"{scope['method']} {clean(path)} {m['status']}")
            await send(m)
        async def refuse(code):
            await logged({"type": "http.response.start", "status": code, "headers": [(b"connection", b"close")]})
            await send({"type": "http.response.body"})
        if path in SIGN_IN_PATHS:
            now = time.time()
            recent[:] = [t for t in recent if t > now - 3600]
            if len(recent) >= SIGN_INS: return await refuse(429)
            recent.append(now)
        body, more, limit = b"", True, MAX_BODY if path == "/mcp" else MAX_SIGN_IN_BODY
        while more:
            m = await receive()
            if m["type"] == "http.disconnect": return
            body, more = body + m.get("body", b""), m.get("more_body", False)
            if len(body) > limit: return await refuse(413)
        whole = [{"type": "http.request", "body": body, "more_body": False}]
        async def replay(): return whole.pop() if whole else await receive()
        await self.app(scope, replay, logged)


def build(cfg, **auth_kw):
    # Agents renew hourly by themselves; that needs "Expire user access tokens" ticked on the GitHub app. Revoking the
    # app on GitHub ends every session at once: the GitHub token is rechecked on each request.
    auth = Auth(owner=cfg["owner_github_id"], client_id=cfg["github_client_id"], client_secret=cfg["github_client_secret"],
                base_url=cfg["public_url"], required_scopes=["read:user"], fastmcp_access_token_expiry_seconds=3600,
                client_registration_ttl_seconds=90 * DAY, allowed_client_redirect_uris=CALLBACKS, consent_csp_policy=CSP, **auth_kw)
    mcp = FastMCP("Menu Services", auth=auth)

    @mcp.tool(annotations={"readOnlyHint": True, "openWorldHint": False})
    def ping() -> str:
        """Check that this agent can reach Menu Services. Returns the agent's name and the time. Changes nothing."""
        c = get_access_token().claims
        now = time.strftime("%F %H:%M")
        log(f"ping from {c['agent']} client={clean(c['agent_id'])}")
        status.update(headline=f"Last ping: {c['agent']} · {now}",
                      lines=[f"{c['agent']} · {now}"] + [l for l in status["lines"] if not l.startswith(c["agent"] + " · ")][:5])
        return f"pong: {c['agent']} reached Menu Services at {now}"

    host = urlsplit(cfg["public_url"]).netloc
    app = mcp.http_app(stateless_http=True, json_response=True, host_origin_protection=True, allowed_hosts=[host],
                       allowed_origins=["*"])  # every tool call needs a bearer token, which a web page cannot borrow
    return Gate(app), auth


def write_status():
    STATUS.parent.mkdir(parents=True, exist_ok=True)
    tmp = STATUS.with_suffix(".tmp")
    tmp.write_text(json.dumps({"heartbeat": time.time(), **status}, ensure_ascii=False))
    tmp.replace(STATUS)


def beat(ppid):
    while True:
        if os.getppid() != ppid: os._exit(0)   # the host died and cannot signal us
        try: write_status()
        except OSError as e: log(f"status: {e}")
        time.sleep(5)


def main():
    import uvicorn
    threading.Thread(target=beat, args=(os.getppid(),), daemon=True).start()
    while True:
        try: cfg = load_config(); break
        except ConfigError as e:
            if status["headline"] != f"Setup: {e}": log(e)
            status.update(state="working", headline=f"Setup: {e}")
            time.sleep(5)
    app, _ = build(cfg)
    status.update(state="ok", headline="Waiting for the first ping")
    uvicorn.run(app, host="127.0.0.1", port=int(os.environ.get("MENU_PORT") or 8710), access_log=False, log_level="warning")


if __name__ == "__main__":
    main()
