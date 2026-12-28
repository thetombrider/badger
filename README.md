# badger
Native Zig coding agent with multi-process sibling peers, hybrid room, MCP, hooks, and plugins

## Performance

Measured on an Apple M1 Mac (8 GiB RAM, macOS 27.3), using a native Zig 0.17.1
`ReleaseFast` build. The binary was **2.54 MiB**. In 30 clean-profile terminal
launches after 3 warmups, the prompt accepted input in **28 ms median / 43 ms
p95**, with **5.5 MiB median peak RSS**. This measures startup, not the memory
footprint of a long session.

### Headless turns

`badger ask --stream-json` against a zero-delay localhost model, with 50 runs
per build and workload after 5 warmups. Cells are median / p95; before and after
used the same build mode and were interleaved.

| Workload | Launch to exit, before → after | `done` to exit, before → after |
| --- | ---: | ---: |
| Response only | 95.89 / 101.03 → **13.18 / 21.19 ms** | 84.46 / 87.60 → **1.39 / 2.56 ms** |
| One `read_file` call | 95.00 / 104.29 → **12.67 / 15.18 ms** | 82.84 / 87.10 → **1.99 / 2.53 ms** |

The peer event watcher used to sleep for 80 ms between polls; stopping it
changed a flag but still had to wait for the sleep to end. It now waits on an
event with the same 80 ms timeout, so shutdown can wake it and drain pending
notifications immediately. This does not remove the separate grace period for
turns that spawn peers. The benchmark excludes provider latency and measures
local overhead, not coding quality.

Reproduce the headless benchmark (Python 3, no API key or model download):

```sh
zig build -Doptimize=ReleaseFast
python3 benchmarks/ask.py zig-out/bin/badger
```

Pass two binary paths to compare builds in the same run.

## Connect an MCP server

In an interactive terminal, type `/mcp` and choose **Add server**, **List
connections**, or **Disconnect server**. Use **↑/↓** to navigate, **Enter** to
select, and **Esc** to cancel. The setup wizard asks for an HTTP endpoint and
optional masked Authorization value, or a local executable and its arguments
(one per field; spaces don't need quoting).

The wizard defaults to a session-only connection. To reconnect at startup,
choose project config (`.badger/config.json`) or global config
(`~/.badger/config.json`). Badger also loads MCP servers declared in plugins.
Only start Badger in workspaces you trust: configured stdio servers run local
commands. Saving an Authorization value to `config.json` writes it in plaintext.

`/mcp list`, `/mcp add ...`, and `/mcp remove ...` work without opening the menu.

## Install plugins

```sh
badger plugin add thetombrider/badger/examples/plugins/jev-guard   # GitHub: owner/repo[/subdir][#ref]
badger plugin add ./my-plugin                                      # local directory, or any git URL
badger plugin list
badger plugin remove jev-guard
```

`add` shows the commands, hooks, and MCP servers in the plugin's `plugin.json` and asks before
installing. Plugins run with your user's permissions, so only install code you trust. Run
`/reload` in sessions that are already open.

| Option | Effect |
| --- | --- |
| `--project` | Use `.badger/plugins` in the current directory instead of `~/.badger/plugins`. |
| `--force` | Replace an installed plugin, for example to update it. |
| `--link` | Symlink a local directory, so your edits apply after `/reload`. |
| `--yes`, `--json` | Skip the confirmation and print JSON, for scripts. |

`remove` deletes the plugin's directory. For a linked plugin it deletes only the link. Files a
plugin saved elsewhere, such as API keys, are kept.

## Resume a saved session

In an interactive Badger session, type `/resume` to list saved sessions in the
current workspace. Use **↑/↓** to choose one, **Enter** to reopen it, or **Esc**
to cancel. You can also type `/resume <id>` to reopen a session directly. Without
a terminal, `/resume` prints the list and you can use the ID to choose a session.

Reopening a session restores its conversation in the current pane and shuts
down peers from the session you leave. Run the command from the pane that owns
the session; close the target session first if it's still open elsewhere.

## Azure Foundry: Choose the API for a deployment

To use the Responses API, add your Azure deployment name under
`providers.azure-foundry.deployments` in `~/.badger/config.json`:

```json
{
  "providers": {
    "azure-foundry": {
      "deployments": {
        "prod-assistant": { "api": "responses" }
      }
    }
  }
}
```

Use the exact deployment name you pass to `--model` or `/model`. Badger does not
infer the API from the name. If you omit the setting or set it to
`"chat_completions"`, Badger uses Chat Completions.

## Restart a completed peer

A peer stays alive after it finishes a task. An agent can call
`restart_agent` with the peer's `name` and a new `task` when the peer is `done`.
The peer keeps its PID, conversation, and workspace. If the process has exited,
`restart_agent` does not spawn a replacement.
