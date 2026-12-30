# Use Badger in a project

Run `badger --help` for command-line options or type `/help` in an interactive session.

## Resume a saved session

Type `/resume` in an interactive session to list saved sessions in the current workspace. Use the arrow keys to choose a session, Enter to open it, or Esc to cancel. Use `/resume <id>` to open a session directly.

Reopening a session restores its conversation in the current pane. It also shuts down peers from the session you leave. Close the target session first if it is open elsewhere.

## Connect an MCP server

Type `/mcp` and choose **Add server**, **List connections**, or **Disconnect server**. Use the arrow keys to navigate, Enter to select, or Esc to cancel. For a new server, enter an HTTP endpoint or a local command and its arguments. Enter one argument per field, without quotes around spaces.

New connections default to the current session. To reconnect at startup, save the connection to project config (`.badger/config.json`) or global config (`~/.badger/config.json`). Plugins can also declare MCP servers.

Use `/mcp list`, `/mcp add ...`, or `/mcp remove ...` to bypass the menu.

For OAuth, leave **Authorization** blank. If the server returns HTTP 401 and advertises a supported OAuth flow, Badger opens your browser. To cancel, press Esc or Ctrl+C in Badger, or deny access in your browser. Badger waits up to two minutes for authorization.

Automatic OAuth requires protected resource metadata and an authorization server that supports public dynamic client registration and PKCE with S256. Use HTTPS for remote servers. Plain HTTP works only on numeric loopback addresses. If automatic OAuth is not available, supply a manual Authorization header.

Badger keeps session-only OAuth credentials in memory. For saved connections, Badger stores access tokens in private files under `~/.badger/mcp-credentials/`, not in `config.json`. These files are not encrypted. Project tokens apply only to the project that saved them.

Badger can reuse saved tokens at startup, but it never opens a browser at startup or in headless mode. To reauthorize, add the server again through `/mcp` or `/mcp add` in a terminal.

`/mcp remove <name>` removes the saved project entry and its local OAuth credential. Use `--global` for the global entry. Use `--no-save` to disconnect without removing saved config or credentials. To revoke provider access, use the provider's account settings.

Only start Badger in workspaces you trust. Local MCP servers run commands with your permissions. If you save a manual Authorization header to `config.json`, Badger stores that header in plaintext.

## Discover Agent Skills

Badger looks for `<skill>/SKILL.md` in this order:

1. `.badger/skills/` in the workspace
2. `.agents/skills/` in the workspace
3. `~/.badger/skills/` in your home directory
4. `~/.agents/skills/` in your home directory

If two skills have the same name, Badger uses the first match. Run `badger skills` to list discovered skills, or use `/skills` in an interactive session. Type `$` in the composer to search for a skill and insert it into your prompt.

## Install plugins

Badger accepts a local directory, a Git URL, or a GitHub source in the form `owner/repo[/subdir][#ref]`. Try the bundled Todo Board plugin from a checkout:

```sh
badger plugin add ./examples/plugins/todo-board
badger plugin list
badger plugin remove todo-board --global
```

Only install plugins you trust. Plugins run with your permissions. The installer shows the plugin’s commands, hooks, and MCP servers before it asks for confirmation. If you already have a session open, run `/reload` after you install or remove a plugin.

| Option | Effect |
| --- | --- |
| `--project` | Use `.badger/plugins` in the workspace instead of `~/.badger/plugins`. |
| `--force` | Replace an installed plugin. |
| `--link` | Symlink a local directory instead of copying it. Use `/reload` to load changes. |
| `--yes` | Skip confirmation. |
| `--json` | Print the result as JSON. |

Removing a linked plugin deletes only the link. Removing a plugin does not delete files it saved outside its installation directory.

## Choose an Azure Foundry API

To use the Responses API for an Azure deployment, add the deployment name under `providers.azure-foundry.deployments` in `~/.badger/config.json`:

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

Use the exact deployment name you pass to `--model` or `/model`. The default is `chat_completions`.

## Restart a completed peer

A peer stays alive after it finishes a task. An agent can call `restart_agent` with the peer’s `name` and a new `task` when the peer is `done`. The peer keeps its process, conversation, and workspace. If the process has exited, `restart_agent` does not start a replacement.
