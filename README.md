# badger
Native Zig coding agent with multi-process sibling peers, hybrid room, MCP, hooks, and plugins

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
