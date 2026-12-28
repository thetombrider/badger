---
name: badger-plugins
description: Author, hot-reload, and test Badger plugins with custom tools, slash commands, lifecycle hooks, and 3-tier inline terminal UI.
---

# Authoring Badger Plugins

Badger discovers plugins automatically from:
- Project-local: `.badger/plugins/<name>/plugin.json`
- Global: `~/.badger/plugins/<name>/plugin.json`

Use `badger plugin add <dir> --link` to install a plugin you are developing, `badger plugin remove <name>` to remove it, and `badger plugin list` to list installed plugins.

After creating or editing a plugin, run `/reload` inside Badger to hot-reload it without restarting the session, and `/plugins` to inspect or toggle plugins (`/plugins disable <name>`, `/plugins enable <name>`).

## 1. Directory Layout & Manifest (`plugin.json`)

```text
.badger/plugins/my-plugin/
  plugin.json
  plugin.py        # any executable: Python, Zig, Node, Rust, shell, etc.
  skills/
    my-skill/
      SKILL.md     # auto-discovered when the plugin is enabled
```

`plugin.json`:
```json
{
  "name": "my-plugin",
  "version": "0.1.0",
  "description": "Short summary shown in /plugins",
  "entry": ["python3", "plugin.py"],
  "skills": ["skills/my-skill/SKILL.md"],
  "hooks": [],
  "peer_profiles": [],
  "mcp_servers": []
}
```
- `"entry"` is optional. Static manifests without `"entry"` can still declare `"skills"`, `"hooks"`, `"peer_profiles"`, and `"mcp_servers"`.
- Any `<plugin_dir>/skills/*/SKILL.md` is auto-discovered automatically; `"skills"` can also list extra relative paths or inline objects `{"name": "...", "description": "...", "body": "..."}` (and RPC plugins can return `"skills"` from `initialize`).
- Relative paths in `"entry"` (e.g. `"plugin.py"`) are resolved relative to the plugin directory.
- Badger also passes `BADGER_PLUGIN_DIR` in the plugin's environment (working directory stays the user's workspace).

## 2. Persistent NDJSON-RPC Protocol (stdio)

Badger spawns the `"entry"` process once per session and speaks newline-delimited JSON-RPC 2.0 over stdin/stdout (write debug logs only to `stderr`, never `stdout`, and flush `stdout` after every line).

### Host -> Plugin requests

1. **`initialize`** (sent once on startup):
   - Params: `{"plugin_name": "...", "plugin_dir": "...", "has_ui": true|false}`
   - Result: declare tools, slash commands, and lifecycle hooks:
     ```json
     {
       "tools": [
         {
           "name": "my_tool",
           "description": "What the LLM should use this tool for",
           "parameters": {
             "type": "object",
             "properties": { "text": { "type": "string" } },
             "required": ["text"]
           }
         }
       ],
       "commands": [
         { "name": "/mycmd", "description": "Shown in / autocomplete" }
       ],
       "hooks": [
         { "event": "pre_tool", "matcher": "bash" }
       ]
     }
     ```
   - Supported hook events: `pre_tool`, `post_tool`, `pre_turn`, `post_turn`, `peer_spawn`, `peer_message`, `session_start`, `session_end`.

2. **`tool/call`**:
   - Params: `{"name": "my_tool", "arguments": { ... }}`
   - Result:
     ```json
     {
       "summary": "my_tool (ok)",
       "output": "Full text returned to the LLM and shown in Ctrl+O",
       "render_lines": ["Tier-2 line 1", "Tier-2 line 2"],
       "is_error": false
     }
     ```
   - `render_lines` (optional, Tier-2 UI) are rendered directly under the tool bullet in the transcript.

3. **`command/run`**:
   - Params: `{"name": "/mycmd", "args": "raw trailing args"}`
   - Result: `{"output": "Printed to terminal", "is_error": false}`

4. **`hook/fire`**:
   - Params: `{"event": "pre_tool", "agent": "main", "tool_name": "bash", "tool_args": "...", "tool_output": "...", "peer_name": "...", "message": "..."}`
   - Result: `{"action": "allow" | "block" | "ask", "reason": "optional message"}`

### Plugin -> Host UI calls (3-tier inline native-scrollback UI)

While handling `initialize`, `tool/call`, `command/run`, or `hook/fire`, the plugin may send JSON-RPC requests back to Badger on `stdout` and read the host's JSON-RPC response on `stdin` before replying to the original request.

| Method | Params | Response `result` |
| --- | --- | --- |
| `ui/notify` | `{"level": "info"\|"warn"\|"error", "message": "..."}` | `{"ok": true}` |
| `ui/set_status` | `{"key": "k", "text": "short text"}` (empty/omit `text` clears) | `{"ok": true}` |
| `ui/set_widget` | `{"key": "k", "lines": ["line 1", "..."]}` (empty `lines` clears) | `{"ok": true}` |
| `ui/confirm` | `{"title": "...", "message": "..."}` | `{"confirmed": true\|false\|null}` |
| `ui/select` | `{"title": "...", "options": ["A", "B"]}` | `{"index": 0\|null, "value": "A"\|null}` |
| `ui/input` | `{"title": "...", "placeholder": "..."}` | `{"value": "text"\|null}` |
| `ui/custom` | `{"title": "...", "lines": ["initial lines..."]}` | `{"result": <final JSON>\|null}` |

#### Tier-3 Interactive Cards (`ui/custom`)
After the plugin sends `ui/custom`, Badger draws an inline bordered card in scrollback and enters a key loop:
- For each keypress, Badger sends a request `ui/key` with `{"key": "up"|"down"|"left"|"right"|"enter"|"esc"|"tab"|"space"|"backspace"|<char>, "width": <cols>}`.
- The plugin responds to `ui/key` with:
  - Keep open & redraw in place: `{"done": false, "lines": ["updated line 1", ...]}`
  - Close card & return to `ui/custom`: `{"done": true, "result": { ... }}`
- Once the plugin returns `done: true`, Badger clears the card and sends the final JSON-RPC response to the plugin's `ui/custom` request.
- Always check `has_ui` from `initialize` (or `null` responses) so tools/commands degrade gracefully in headless `--json` / sibling-peer runs.

## 3. Minimal Python Plugin Template

```python
#!/usr/bin/env python3
import json, sys

next_id = 1

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def call_host(method, params, on_nested=None):
    global next_id
    req_id = next_id
    next_id += 1
    send({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params})
    while True:
        raw = sys.stdin.readline()
        if not raw:
            return None
        msg = json.loads(raw)
        if "method" in msg and on_nested:
            res = on_nested(msg["method"], msg.get("params", {}))
            send({"jsonrpc": "2.0", "id": msg["id"], "result": res})
            continue
        if msg.get("id") == req_id:
            return msg.get("result")

for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    req = json.loads(raw)
    rid, method, params = req.get("id"), req.get("method"), req.get("params", {})
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": rid, "result": {
            "tools": [],
            "commands": [{"name": "/hello", "description": "Say hello"}],
            "hooks": [],
        }})
    elif method == "command/run" and params.get("name") == "/hello":
        call_host("ui/notify", {"level": "info", "message": "Hello from plugin!"})
        send({"jsonrpc": "2.0", "id": rid, "result": {"output": "Done.", "is_error": False}})
    else:
        send({"jsonrpc": "2.0", "id": rid, "result": {}})
```

## 4. Testing Checklist

1. Verify `plugin.json` is valid JSON and `"entry"` runs standalone (`python3 plugin.py`).
2. Test RPC round-trip by piping `initialize`, `tool/call`, and `command/run` JSON lines into the plugin.
3. Run `/reload` in Badger, verify the plugin shows `[on] <name> (rpc ...)` in `/plugins`, and exercise its tools, commands, and UI cards.
