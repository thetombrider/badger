# badger
Native Zig coding agent with multi-process sibling peers, hybrid room, MCP, hooks, and plugins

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
