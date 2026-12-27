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
