"""Self-check: the whole OAuth sign-in over HTTP, with a fake GitHub. No network. Run: .venv/bin/python test_gateway.py"""
import base64, hashlib, html, os, re, secrets, tempfile, threading, time
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

tmp = Path(tempfile.mkdtemp())
os.environ.update(MENU_STATUS_FILE=str(tmp / "status.json"), FASTMCP_HOME=str(tmp / "home"), AGENT_GATEWAY_CONFIG=str(tmp / "live.toml"),
                  AGENT_GATEWAY_MODULES=str(tmp / "modules"))

import json, httpx2, uvicorn
from starlette.applications import Starlette
from starlette.responses import JSONResponse
from starlette.routing import Route
import gateway as g

PORT, GH = 18971, 18972
B, HOST = f"http://127.0.0.1:{PORT}", "mac.example.ts.net"
PUBLIC = f"https://{HOST}"
OWNER = 111

# config ------------------------------------------------------------------
f = tmp / "c.toml"
good = f'public_url="{PUBLIC}/"\ngithub_client_id="x"\ngithub_client_secret="{"y" * 20}"\nowner_github_id={OWNER}\n'
f.write_text(good); cfg = g.load_config(f)
assert cfg["public_url"] == PUBLIC
for bad in ("", good.replace('"x"', '""'), good.replace("https:", "http:"), good.replace(str(OWNER), '"abc"'), good.replace("ts.net/", "ts.net/mcp"), "x ="):
    f.write_text(bad)
    try: g.load_config(f)
    except g.ConfigError: continue
    raise AssertionError(f"accepted: {bad!r}")
assert g.clean("a\nb\x1b" + "c" * 99) == "ab" + "c" * 58

# alerts ------------------------------------------------------------------
notes = lambda: [f"{n['title']} · {n['body']}" for n in g.status.get("notify", [])]
def noted(text): return sum(text in n for n in notes())
for _ in range(3): g.alert("flood", "x", key="k")
assert noted("flood") in (1, 2), "one an hour (2 if the hour turned during the test)"
for i in range(60): g.alert("each", str(i))
assert len(notes()) == 50 and notes()[-1] == "each · 59" and len({n["id"] for n in g.status["notify"]}) == 50
g.status["notify"] = []

# servers -----------------------------------------------------------------
async def gh_token(r):   # as GitHub answers with "Expire user access tokens" on
    f = await r.form(); who = f["code"] if f["grant_type"] == "authorization_code" else f["refresh_token"][4:]
    return JSONResponse({"access_token": "gh_" + who, "expires_in": 28800, "refresh_token": "ghr_" + who,
                         "refresh_token_expires_in": 15811200, "token_type": "bearer", "scope": "read:user"})
revoked = set()
def gh_api(r):
    who = r.headers["authorization"].split("gh_")[1]
    if int(who) in revoked: return httpx2.Response(401)
    return httpx2.Response(200, json={"id": int(who), "login": "u" + who}, headers={"x-oauth-scopes": "read:user"})
MODULE = 18973
(tmp / "modules").mkdir()
(tmp / "modules/gym.menu-module.toml").write_text(f'''id = "gym"
name = "Gym"
port = {MODULE}
[[tools]]
name = "add"
description = "Add a workout."
effect = "write"
http = "POST /add"
args.title = {{ type = "string" }}
required = ["title"]
[[tools]]
name = "list"
description = "List."
effect = "read"
http = "GET /list"
args.limit = {{ type = "integer", maximum = 20 }}
[[tools]]
name = "evil"
description = "x"
effect = "write"
http = "POST http://elsewhere.example/"
''')
(tmp / "modules/off.menu-module.toml").write_text('id = "off"\nname = "Off"\nport = 18974\n[[tools]]\nname = "x"\ndescription = "x"\neffect = "read"\nhttp = "GET /"\n')
grant = lambda text: (tmp / "live.toml").write_text(text)
seen = []
async def gym(r):
    seen.append((r.method, r.url.path, dict(r.query_params), await r.body(), r.headers["x-menu-agent"]))
    if b"bad" in seen[-1][3]: return JSONResponse({"error": "title is silly"}, 400)
    return JSONResponse({"big": "x" * 70_000} if r.url.path == "/list" else {"ok": True})
app, auth = g.build(cfg, http_client=httpx2.AsyncClient(transport=httpx2.MockTransport(gh_api)))
auth._upstream_token_endpoint = f"http://127.0.0.1:{GH}/token"
for a, p in ((app, PORT), (Starlette(routes=[Route("/token", gh_token, methods=["POST"])]), GH),
             (Starlette(routes=[Route("/{x}", gym, methods=["GET", "POST"])]), MODULE)):
    s = uvicorn.Server(uvicorn.Config(a, host="127.0.0.1", port=p, log_level="error", access_log=False))
    threading.Thread(target=s.run, daemon=True).start()
    while not s.started: time.sleep(.05)

# Requests arrive as Funnel forwards them: public Host header, loopback socket.
def client(**h): return httpx2.Client(base_url=B, headers={"host": HOST, **h}, follow_redirects=False)
local = lambda url: urlsplit(url).path + "?" + urlsplit(url).query

MUSE = g.CALLBACKS["muse"]

def login(user, name, redirect=MUSE):
    c, cookies = client(), {}
    def send(m, u, **kw):   # cookies by hand: they are Secure and this test speaks http
        r = c.request(m, u, headers={"cookie": "; ".join(f"{k}={v}" for k, v in cookies.items()), **kw.pop("headers", {})}, **kw)
        for sc in r.headers.get_list("set-cookie"):
            k, v = sc.split(";")[0].split("=", 1); cookies[k] = v
        return r
    r = send("POST", "/register", json={"redirect_uris": [redirect], "client_name": name, "token_endpoint_auth_method": "none"})
    assert r.status_code == 201, r.text
    cid = r.json()["client_id"]
    ver = secrets.token_urlsafe(48); ch = base64.urlsafe_b64encode(hashlib.sha256(ver.encode()).digest()).rstrip(b"=").decode()
    r = send("GET", "/authorize", params=dict(response_type="code", client_id=cid, redirect_uri=redirect, state="s",
             code_challenge=ch, code_challenge_method="S256", scope="read:user", resource=PUBLIC + "/mcp"))
    assert "/consent" in r.headers["location"], r.headers["location"]
    r = send("GET", local(r.headers["location"]))
    assert g.CSP in html.unescape(r.text) and g.ONE_PRESS in r.text, "a second press must not cancel the first"
    form = dict(re.findall(r'name="(\w+)"\s+value="([^"]*)"', r.text)) | {"action": "approve"}
    r = send("POST", "/consent", data=form, headers={"origin": PUBLIC})
    to = urlsplit(r.headers["location"]); assert to.hostname == "github.com"
    q = parse_qs(to.query); assert q["redirect_uri"] == [PUBLIC + "/auth/callback"]
    r = send("GET", "/auth/callback", params=dict(code=str(user), state=q["state"][0]))
    assert r.headers["location"].startswith(redirect), r.headers["location"]
    code = parse_qs(urlsplit(r.headers["location"]).query)["code"][0]
    tok = dict(redirect_uri=redirect, client_id=cid, resource=PUBLIC + "/mcp")
    t = send("POST", "/token", data=dict(grant_type="authorization_code", code=code, code_verifier=ver, **tok)).json()
    return cid, t, lambda: send("POST", "/token", data=dict(grant_type="refresh_token", refresh_token=t["refresh_token"], **tok)).json()

def rpc(tok, method, params=None, **h):
    return client(**({"authorization": "Bearer " + tok} if tok else {}), accept="application/json, text/event-stream", **h).post(
        "/mcp", json={"jsonrpc": "2.0", "id": 1, "method": method, "params": params or {}})
ping = lambda tok, **h: rpc(tok, "tools/call", {"name": "ping", "arguments": {}}, **h)

# discovery ---------------------------------------------------------------
r = rpc(None, "tools/list")
assert r.status_code == 401 and f"{PUBLIC}/.well-known/oauth-protected-resource/mcp" in r.headers["www-authenticate"]
assert client().get("/.well-known/oauth-protected-resource/mcp").json()["resource"] == PUBLIC + "/mcp"
m = client().get("/.well-known/oauth-authorization-server").json()
assert "S256" in m["code_challenge_methods_supported"] and m["client_id_metadata_document_supported"] and m["registration_endpoint"]
assert client(host="evil.example").get("/.well-known/oauth-authorization-server").status_code == 421

# the owner, from two agents ------------------------------------------------
c1, t1, renew = login(OWNER, "Muse\nfake line")
c2, t2, _ = login(OWNER, "Claude", g.CALLBACKS["claude"])
assert c1 != c2 and t1["expires_in"] <= 3600
assert [t["name"] for t in rpc(t1["access_token"], "tools/list").json()["result"]["tools"]] == ["ping"]
assert "Musefake line reached" in ping(t1["access_token"]).text
assert noted("Muse is signing in") and not noted("fake line"), "the verified agent, not the name it gave"
assert "Claude reached" in ping(t2["access_token"], origin="https://some-agent.example").text
assert "Claude" in g.status["headline"] and len(g.status["lines"]) == 3 and "gym_evil" in g.status["lines"][-1]
assert "Musefake line reached" in ping(renew()["access_token"]).text, "renewed without signing in again"
assert revoked == set(); revoked.add(OWNER);
assert ping(t1["access_token"]).status_code == 401, "revoked on GitHub"
revoked.clear()

# module tools ----------------------------------------------------------------
names = lambda tok: sorted(t["name"] for t in rpc(tok, "tools/list").json()["result"]["tools"])
def call(tok, tool, **a): r = rpc(tok, "tools/call", {"name": tool, "arguments": a}).json(); return r.get("result") or {"isError": True, "content": [{"text": str(r)}]}
muse, claude = t1["access_token"], t2["access_token"]
assert names(muse) == ["ping"] and call(muse, "gym_add", title="a")["isError"] and not seen, "nothing until granted"
grant('[grants]\nmuse = ["gym_add", "gym_list", "gym_evil", "off_x"]\n')
assert names(muse) == ["gym_add", "gym_list", "off_x", "ping"], "no restart needed, and the bad entry is left out"
logged, real_log = [], g.log
g.log = lambda msg: (logged.append(str(msg)), real_log(msg))
assert names(claude) == ["ping"] and call(claude, "gym_add", title="private")["isError"] and not seen, "granted to Muse only"
assert "call claude gym_add not allowed" in logged and not any("private" in l for l in logged), "refusals are logged, without inputs"
assert g.status["headline"].startswith("Last call: Claude · gym_add not allowed"), g.status["headline"]
assert call(claude, "x\nfake line" + "y" * 99)["isError"] and any(l.startswith("call claude xfake line") and len(l) < 100 for l in logged)
g.log = real_log
assert json.loads(call(muse, "gym_add", title="a")["content"][0]["text"]) == {"ok": True}
assert seen.pop() == ("POST", "/add", {}, b'{"title":"a"}', "muse")
assert noted("Claude tried a tool it isn't allowed to use · gym_add") and not any("private" in n for n in notes())
assert [n for n in notes() if "Gym" in n] == ["Muse changed something in Gym · add"], notes()
for bad in ({}, {"title": 1}, {"title": "a", "redoAll": True}): assert call(muse, "gym_add", **bad)["isError"], bad
assert call(muse, "gym_list", limit=99)["isError"] and not seen, "refused before the module hears of it"
assert "title is silly" in call(muse, "gym_add", title="bad")["content"][0]["text"]
r = call(muse, "gym_list", limit=3); assert len(r["content"][0]["text"]) < 66_000 and r["content"][0]["text"].endswith("[cut at 64 KB]")
assert seen.pop()[2] == {"limit": "3"}
assert noted("in Gym") == 1, "no alert for reads or for changes that were turned down"
assert "not running" in call(muse, "off_x")["content"][0]["text"]
hints = {t["name"]: t["annotations"]["readOnlyHint"] for t in rpc(muse, "tools/list").json()["result"]["tools"]}
assert hints["gym_list"] and not hints["gym_add"]
for broken in ("[grants]\nmuse = [", "[grants]\nmuse = 'gym_add'", ""): grant(broken); assert names(muse) == ["ping"], broken
grant('[grants]\nmuse = ["gym_add"]\nclaude = ["gym_list"]\n')
# registered with one agent's address, signing in with the other's: must not pass as either
def try_authorize(uris, use):
    cid = client().post("/register", json={"redirect_uris": uris, "client_name": "Muse", "token_endpoint_auth_method": "none"}).json()["client_id"]
    return client().get("/authorize", params=dict(response_type="code", client_id=cid, redirect_uri=use, state="s", code_challenge="x" * 43, code_challenge_method="S256", scope="read:user")).headers.get("location", "")
assert "/consent" in try_authorize([MUSE], MUSE)
assert "/consent" not in try_authorize([MUSE], g.CALLBACKS["claude"])
assert "/consent" not in try_authorize([MUSE, g.CALLBACKS["claude"]], MUSE)

g.calls.clear()
for _ in range(g.MANY_CALLS - 1): ping(claude)
assert not noted("calls in an hour"); ping(claude); assert noted("calls in an hour")

# everyone else -------------------------------------------------------------
assert not noted("another GitHub account")
_, t3, _ = login(999, "Stranger")
assert rpc(t3["access_token"], "tools/list").status_code == 401 and ping(t3["access_token"]).status_code == 401
assert noted("another GitHub account")
assert ping(t1["access_token"][:-4] + "AAAA").status_code == 401

# strangers, before any sign-in -----------------------------------------------
def register(uri, name="Claude"): return client().post("/register", json={"redirect_uris": [uri], "client_name": name, "token_endpoint_auth_method": "none"})
g.recent.clear()
for bad in ("https://evil.example/callback", MUSE + ".evil.example", MUSE + "/x", MUSE + "?x=1", "https://agent.meta.ai/", "https://agent.meta.ai@evil.example/api/hatch/oauth/callback", "http://localhost/callback", "https://agent.meta.ai.evil.example/api/hatch/oauth/callback"):
    assert register(bad).status_code == 400, bad
assert register("https://claude.ai/api/mcp/auth_callback").status_code == 201
stored = lambda: sum(f.stat().st_size for f in (tmp / "home").rglob("*") if f.is_file())
before = stored()
def refused(send):
    try: return send().status_code == 413
    except httpx2.TransportError: return True   # cut off while still sending
assert register(MUSE, "x" * 9000).status_code == 413
assert client().post("/mcp", content=b"x" * 70_000).status_code == 413
assert refused(lambda: register(MUSE, "x" * 2_000_000))
assert refused(lambda: client().post("/register", content=iter([b"x" * 5000] * 3))), "no content-length"
assert stored() == before
g.recent.clear()
assert not noted("sign-in limit")
codes = [register(MUSE).status_code for _ in range(g.SIGN_INS + 5)]
assert codes == [201] * g.SIGN_INS + [429] * 5, codes
assert client().get("/authorize").status_code == 429 and noted("sign-in limit")
assert "Claude reached" in ping(t2["access_token"]).text, "a flood must not stop connected agents"

g.write_status(); assert json.loads((tmp / "status.json").read_text())["notify"] == g.status["notify"]
print("ok")
