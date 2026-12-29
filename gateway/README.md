# Agent gateway

Lets outside AI agents use the tools that installed modules offer, as a custom connector. An agent sees only what the owner
granted it. The idea and the rules for adding a connector are in the [main README](../README.md#agent-connectors).

## Set up

Run `./install.sh`, then fill in the config file it writes. The comments there explain each value. The menu entry
**Open Config** opens it again later.

## Give an agent a tool

List the tool under the agent's name in the `[grants]` part of the config. Tools are listed one by one, so a tool added to a
module later is not shared until you list it. Removing it takes effect at once.

After changing which tools a module offers, restart the gateway. Its log then lists every tool, and any that is disabled and why.

## Use it safely

- Approve only a sign-in you started yourself.
- Pause the module to cut off every agent.
- Read the notifications. You get one on the Mac when an agent changes something, starts to sign in, tries a tool it isn't
  granted or calls unusually often, and when a stranger signs in or floods the sign-in page. Reads are not announced.
- Results leave your Mac and go to the agent's provider.

## Check

```sh
.venv/bin/python test_gateway.py
```

Runs a full sign-in and the tool rules without network access.
