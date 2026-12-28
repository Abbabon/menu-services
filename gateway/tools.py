"""Module tools: the `[[tools]]` entries of installed manifests, offered to the agents that were granted them.

An agent can only send the declared inputs to the declared route. Contract: SPEC.md, "Tools".
"""
import re, time, tomllib
from pathlib import Path

import httpx2, jsonschema
from fastmcp.exceptions import ToolError
from fastmcp.server.dependencies import get_access_token
from fastmcp.tools.base import Tool, ToolResult
from mcp_types import TextContent, ToolAnnotations
from pydantic import Field

MAX_RESULT, TIMEOUT = 64 * 1024, 60
ROUTE = re.compile(r"(GET|POST|PUT|PATCH) (/[A-Za-z0-9/_.-]*)")


class ModuleTool(Tool):
    module: str = Field(exclude=True)
    method: str = Field(exclude=True)
    url: str = Field(exclude=True)
    done: object = Field(exclude=True)     # done(agent, tool, outcome, seconds)

    async def run(self, arguments):
        agent, t0, outcome = get_access_token().claims["agent_key"], time.monotonic(), "refused"
        try:
            err = next(iter(jsonschema.Draft202012Validator(self.parameters).iter_errors(arguments)), None)
            if err: raise ToolError(f"{err.json_path}: {err.message[:300]}")
            outcome = "failed"
            async with httpx2.AsyncClient(timeout=TIMEOUT, trust_env=False, follow_redirects=False) as c:
                sent = {"params": arguments} if self.method == "GET" else {"json": arguments}
                try: r = await c.request(self.method, self.url, headers={"x-menu-agent": agent}, **sent)
                except httpx2.ConnectError: raise ToolError(f"{self.module} is not running on the Mac.")
                except httpx2.TimeoutException: raise ToolError(f"{self.module} did not answer in {TIMEOUT} seconds. Check whether it worked before trying again.")
            text = r.text
            if len(r.content) > MAX_RESULT: text = r.content[:MAX_RESULT].decode(errors="ignore") + "\n[cut at 64 KB]"
            if r.status_code >= 300:
                outcome = f"failed {r.status_code}"
                try: text = str(r.json()["error"])
                except (ValueError, KeyError, TypeError): text = f"{self.module} answered {r.status_code}"
                raise ToolError(text[:2000])
            outcome = "ok"
            return ToolResult(content=[TextContent(type="text", text=text)])
        finally: self.done(agent, self.name, outcome, time.monotonic() - t0)


def make(m, t, granted, done):
    """One manifest entry to a tool. Raises on anything the contract does not allow."""
    extra = set(t) - {"name", "description", "effect", "http", "args", "required"}
    if extra: raise ValueError(f"unknown key {sorted(extra)[0]}")
    name = f"{m['id']}_{t['name']}"
    if not re.fullmatch(r"[A-Za-z0-9_-]{1,64}", name): raise ValueError("bad name")
    if t["effect"] not in ("read", "write"): raise ValueError("effect must be read or write")
    route = ROUTE.fullmatch(t["http"])
    if not route: raise ValueError('http must look like "POST /api/thing"')
    if type(m.get("port")) is not int: raise ValueError("the module has no port")
    schema = {"type": "object", "properties": t.get("args", {}), "required": t.get("required", []), "additionalProperties": False}
    jsonschema.Draft202012Validator.check_schema(schema)
    if set(schema["required"]) - set(schema["properties"]): raise ValueError("required names an unknown input")
    return ModuleTool(name=name, description=t["description"], parameters=schema, module=m.get("name", m["id"]), method=route[1],
                      url=f"http://127.0.0.1:{m['port']}{route[2]}", done=done,
                      annotations=ToolAnnotations(read_only_hint=t["effect"] == "read", open_world_hint=False),
                      auth=lambda ctx: bool(ctx.token) and name in granted(ctx.token.claims.get("agent_key")))


def load(folder, granted, done):
    """All valid tools, and one line per entry that is not."""
    tools, bad = {}, []
    for f in sorted(Path(folder).glob("*.menu-module.toml")):
        try: m = tomllib.loads(f.read_text())
        except (OSError, tomllib.TOMLDecodeError): continue    # the host already reports a broken manifest
        for t in m.get("tools", []):
            try:
                tool = make(m, t, granted, done)
                if tool.name in tools: raise ValueError("declared twice")
                tools[tool.name] = tool
            except (ValueError, KeyError, TypeError, AttributeError, jsonschema.SchemaError) as e:
                bad.append(f"{f.name.split('.')[0]}_{t.get('name') if isinstance(t, dict) else '?'}: {str(e).splitlines()[0][:120]}")
    return list(tools.values()), bad
