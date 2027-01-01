# Architecture Review: `badger`

> Historical review. Badger no longer includes the peer bus described here.

**Repository:** `thetombrider/badger`  
**Scope:** Full codebase (`src/`, `build.zig`, `build.zig.zon`, `README.md`, `examples/`) — 20 Zig source files, 21,335 LOC, zero external Zig dependencies  
**Review Mode:** Independent, read-only architecture audit (no source code modified)

---

## 1. Executive Summary

`badger` is a native Zig (0.17.1) agentic coding CLI with multi-process sibling peers, a filesystem-backed IPC bus, streaming LLM completions (Chat Completions + Azure Foundry Responses API), MCP (stdio & HTTP), lifecycle hooks, smart tool approvals, and a 3-tier bidirectional JSON-RPC plugin host.

**Core strengths:**
- **Zero external dependencies & fast native runtime:** Self-contained Zig codebase with no third-party packages; `types.zig`, `ui.zig`, `markdown.zig`, `markdown_table.zig`, `approvals.zig`, and `plugin_install.zig` are well-scoped and clean.
- **Thoughtful security & isolation primitives in leaf modules:** `approvals.zig` performs symlink resolution and shell construct analysis; `plugin_install.zig` uses arena-scoped staging outside `plugins/` with atomic swap and rollback; `provider.zig` cancels stalled HTTP streams cleanly via `Io.Select`.

**Primary architectural weaknesses:**
1. **Severe God-Module concentration in `src/cli.zig` (6,499 LOC / 30.5% of the codebase):** `CliContext` combines terminal raw-mode I/O, ANSI scrollback/composer layout, slash-command routing, session switching, provider/model hot-swap, MCP setup wizard, approval prompt rendering, clipboard/image attachment, and concurrent input/output synchronization into a single 50-field struct and file.
2. **`AgentHub` acts as a hybrid IPC bus + process spawner + terminal multiplexer + git worktree manager + service locator (`src/hub.zig`, 1,263 LOC):** Coupling IPC operations to `ProviderConfig`, `HookRegistry`, `McpManager`, and `PluginManager` forces `badger ls/send/read/wait/stop` in `src/main.zig` to construct dummy subsystem instances just to read peer files.
3. **Three divergent, inconsistent peer-spawning implementations (`src/hub.zig` + `src/swarm.zig`) with real defects:** One branch leaks API keys via `--api-key` in process `argv` (`swarm.zig:168-171`), while the headless branch in `hub.zig:738-758` drops `--session`, `--api-version`, and passes relative `self.bus_dir` instead of `bus_arg` when using git worktrees.
4. **Non-atomic, $O(N^2)$ JSONL persistence and split room-writing logic (`src/session.zig` + `src/agent.zig`):** `session.appendLineToFile` reads, copies, and rewrites the entire file (up to 8 MiB) on every message, creating a multi-process lost-update race on `room.jsonl`, while `agent.zig` duplicates room serialization with a different append mechanism and a brittle `"/bus"` suffix heuristic.
5. **Split ownership of `config.json` across `src/config.zig` and `src/plugins.zig`:** Neither module owns the complete schema; `config.zig` must re-read the file during writes (`writeUnmanagedConfigFields`) to avoid clobbering keys owned by `plugins.zig`.
6. **Subtle concurrency, resource-lifecycle, and IPC reliability defects:** Unbounded `events/` directory growth and `seen_events` map in `hub.zig`; potential stderr pipe deadlock in `hooks.zig:runShellHook`; per-turn mutation of shared `PluginManager` handler slots by `Agent`; and non-atomic/inconsistent file writes across `auth.zig`, `config.zig`, and `hub.zig`.

---

## 2. Architecture Overview

`badger` is organized as a single Zig library module (`src/root.zig`, re-exported as `"badger"`) consumed by a single executable entrypoint (`src/main.zig`).

### Execution Entry Points
All execution begins in `src/main.zig:main` (line 330), which parses CLI flags into a flat `ParsedArgs` struct (`src/main.zig:27-64`) and dispatches across 16 `Mode` variants:
- **Lightweight / standalone subcommands:** `help`, `version`, `sessions`, `skills`, `login`, `logout`, `plugin` (delegated to `plugin_install.run`).
- **Swarm control subcommands:** `ls`, `send`, `read`, `wait`, `stop` (resolve target bus via `swarm.resolveTarget`, construct a dummy `AgentHub`, and delegate to `swarm.cmd*`).
- **Agent runtime modes:**
  - `spawn`: resolves/creates a session bus and spawns a detached `badger peer` or terminal pane via `swarm.cmdSpawn`.
  - `peer`: headless sibling worker loop (`agent.runPeerProcess`), registering on the IPC bus and polling its inbox until shutdown.
  - `ask`: single-turn non-interactive execution (`cli.runAsk`), supporting plain text, `--json`, and `--stream-json`.
  - `interactive` (default): full TTY/non-TTY REPL (`cli.runInteractive`), wiring `UiHost` callbacks, `pre_tool` approval hook, background bus event watcher, and working-turn input thread.

### End-to-End Execution Flows

1. **Interactive Turn Flow:**
   `main.zig` → `cli.runInteractive` → `readInlineInputTty` → `executeInteractiveTurnOpts` → spawns `watchWorkingInput` thread → `agent.runTurnWithImages`:
   - Dispatches `pre_turn` hook via `hub.hook_reg`.
   - Persists user message via `session.appendMessage`.
   - Temporarily binds `"peers"` tool provider handler on `hub.plugin_mgr` to `self` (`agent.zig:182-183`).
   - Collects tool definitions from `hub.plugin_mgr` and `hub.mcp_mgr`.
   - Loops up to `max_steps` (25): injects unread peer messages → calls `provider.streamCompletion` (with `Io.Select` cancellation race) → streams deltas to `cli.onTextDelta` → persists assistant message → dispatches each tool call through `pre_tool` hook (shell → RPC plugin → native approval card) → `plugin_mgr.tryCallTool` / `mcp_mgr.tryCallTool` → `post_tool` hook → records trace & publishes bus event → persists tool message.
   - Dispatches `post_turn` hook.

2. **Multi-Process Peer Collaboration Flow:**
   - Spawner invokes `spawn_agent` tool (`agent.zig:497-562`) or `badger spawn` (`swarm.zig:104-270`).
   - Optional `git worktree add` creates `.badger/sessions/<sid>/worktrees/<name>`.
   - Child process (`badger peer` or interactive `badger --bus ...`) registers `<bus>/peers/<name>.json` and polls `<bus>/inbox/<name>/*.json` every 100 ms (`hub.zig:874-892`).
   - Events are written as individual JSON files under `<bus>/events/` and polled every 80 ms by `AgentHub.watcherLoop` (`hub.zig:331-338`) on a dedicated OS thread, forwarding to `cli.onBusEvent`.

3. **Plugin & MCP Lifecycle Flow:**
   - `PluginManager.loadAll` (`plugins.zig:660-686`) registers built-in tool providers (`core-tools`, `peers`, `approvals`), then parses `.badger/config.json`, `.badger/plugins/*/plugin.json`, `~/.badger/config.json`, and `~/.badger/plugins/*/plugin.json`.
   - RPC plugins spawn persistent stdio child processes speaking NDJSON-RPC 2.0 (`badger-plugin/1`), with bidirectional `ui/*` callbacks routed synchronously through `UiHost` → `CliContext`.
   - MCP servers (stdio or HTTP) are connected eagerly during `loadAll` via `McpManager.addAndConnect`.

### Shared State, Global State & Resource Ownership
- **Global mutable state:** Minimal — only one module-level mutable variable exists across `src/`: `config.zig:187` (`var atomic_tmp_seq: std.atomic.Value(u64) = .init(0)`).
- **Concurrency & locks:**
  - `AgentHub`: owns `watcher_thread: ?std.Thread`, `watcher_stop: Io.Event`, `mutex: Io.Mutex` (guards `children` and `traces`), `event_poll_mutex: Io.Mutex` (guards `seen_events` and event directory scan).
  - `CliContext`: spawns per-turn `watchWorkingInput` `std.Thread` during interactive turns; `out_mutex: Io.Mutex` guards terminal output, composer state, `pending_events`, `working_draft`, and `queued_input`; `cancel_flag` and `approval_active` atomics coordinate cancellation and modal handoff.
  - `UiHost`, `McpServer`, `RpcPluginProcess`: each holds an internal `Io.Mutex`.
- **Filesystem as shared cross-process state:** `.badger/sessions/<id>/{room.jsonl, agents/<name>.jsonl, bus/{peers,inbox,events,shutdown}}`, `~/.badger/{config.json, auth.json, approvals.json}`.

### Documentation vs. Implementation Discrepancies
- **`build.zig.zon:12` vs `src/main.zig:6` / `src/provider.zig:822` / `src/mcp.zig:135`:** Package version in `build.zig.zon` is `"0.0.0"`, whereas `main.zig`, `provider.zig`, `mcp.zig`, and `plugins.zig` hardcode `"0.1.0"`.
- **`README.md` (`badger plugin add`) vs `src/main.zig:95-99`:** `main.zig` forwards `args[i + 1 ..]` to `plugin_install.run` along with `parsed.json_output`, which works if `--json` is before or after `plugin`, but other global flags placed before `plugin` are silently ignored.
- **`src/root.zig:19-37`:** `markdown_table.zig` is not re-exported or referenced in `root.zig`'s `test` block (only tested if `markdown.zig` transitively references its tests; unit tests inside `markdown_table.zig` are skipped unless referenced).

---

## 3. Mermaid Architecture Diagram

```mermaid
flowchart TB
    subgraph Entry["Entrypoint"]
        MAIN["src/main.zig<br/>CLI arg parsing &amp; mode router"]
    end

    subgraph Presentation["Presentation &amp; Interactive Shell"]
        CLI["src/cli.zig (6,499 LOC)<br/>REPL, TTY raw-mode, slash cmds,<br/>approval cards, MCP wizard, session switch"]
        MD["src/markdown.zig"]
        MDT["src/markdown_table.zig"]
        UI["src/ui.zig<br/>UiHost &amp; UiBackend"]
    end

    subgraph Core["Agent Runtime &amp; Orchestration"]
        AGENT["src/agent.zig<br/>Turn loop, peer tools, peer process"]
        HUB["src/hub.zig<br/>IPC bus, event watcher, terminal spawner,<br/>git worktrees, subsystem container"]
        SWARM["src/swarm.zig<br/>CLI swarm cmds (spawn/ls/send/read/wait/stop)"]
    end

    subgraph Subsystems["Capabilities &amp; Policy"]
        PLUGINS["src/plugins.zig (1,960 LOC)<br/>Manifest/RPC plugins, config.json loader,<br/>tool provider registry"]
        PINST["src/plugin_install.zig<br/>badger plugin add/remove/list"]
        TOOLS["src/tools.zig<br/>Builtin FS &amp; bash tools"]
        HOOKS["src/hooks.zig<br/>Native, RPC &amp; shell lifecycle hooks"]
        APPROVALS["src/approvals.zig<br/>Risk classification &amp; bash/path policy"]
        MCP["src/mcp.zig<br/>Stdio &amp; HTTP MCP client"]
    end

    subgraph Infra["Infrastructure &amp; Persistence"]
        PROVIDER["src/provider.zig<br/>HTTP/SSE client (Chat Completions &amp; Responses)"]
        CONFIG["src/config.zig<br/>config.json, approvals.json, skills, AGENTS.md"]
        AUTH["src/auth.zig<br/>Keychain, Secret Service, auth.json, OAuth PKCE"]
        SESSION["src/session.zig<br/>Session JSONL &amp; room.jsonl"]
        TYPES["src/types.zig<br/>Shared domain models &amp; provider presets"]
    end

    MAIN --> CLI & AGENT & HUB & SWARM & CONFIG & AUTH & SESSION & PLUGINS & PINST & HOOKS & MCP & APPROVALS & TYPES

    CLI --> AGENT & HUB & MD & SESSION & HOOKS & APPROVALS & CONFIG & AUTH & UI & MCP & PLUGINS & TYPES
    MD --> MDT

    AGENT --> PROVIDER & TOOLS & HUB & SESSION & TYPES
    AGENT -. "inline @import" .-> HOOKS & PLUGINS

    SWARM --> HUB & SESSION & TYPES
    HUB --> HOOKS & MCP & PLUGINS & SESSION & TYPES

    PLUGINS --> TOOLS & HOOKS & MCP & UI & CONFIG & TYPES
    TOOLS --> CONFIG & TYPES
    PROVIDER --> TYPES
    CONFIG --> TYPES
    SESSION --> TYPES
    MCP --> TYPES
```

---

## 4. Module Responsibility Map

| Module | LOC | Primary Responsibility | Cohesion Assessment |
|---|---:|---|---|
| `src/types.zig` | 281 | Core data types (`Message`, `ToolCall`, `Usage`, `ProviderConfig`, `ToolDef`) and `ProviderPreset` env/default resolution | **Medium** — mixes pure data models with provider-specific env-var lookup logic and a hardcoded model catalog (`opencode_go_models`). |
| `src/root.zig` | 37 | Public library re-exports and test aggregation | **High** — thin facade; omits `markdown_table.zig` from explicit test reference. |
| `src/main.zig` | 954 | Binary entrypoint, flat CLI argument parser, config/auth bootstrapping, terminal detection, mode routing | **Low–Medium** — mixes arg parsing for 16 subcommands, system-prompt assembly, approval policy hydration, and terminal emulator detection. |
| `src/cli.zig` | 6,499 | Everything interactive & formatted: TTY raw-mode editor, resize/reflow math, composer autocomplete, slash commands, approval cards, MCP wizard, `/login` wizard, `/resume` picker, JSON/NDJSON `ask` output, clipboard images, concurrent turn input watcher | **Very Low (God Module)** — 10+ distinct subsystems fused into one file and one 50-field `CliContext` struct. |
| `src/agent.zig` | 734 | Multi-step LLM reasoning loop, tool dispatch orchestration, peer tool execution (`spawn_agent`, `restart_agent`, `send_message`, `read_messages`, `list_agents`), standalone `runPeerProcess` loop | **Medium** — owns both the generic LLM turn loop and concrete peer-tool implementations + duplicated `room.jsonl` persistence. |
| `src/hub.zig` | 1,263 | Filesystem IPC bus (`peers/`, `inbox/`, `events/`, `shutdown`), background event watcher thread, 12-terminal process spawner, git worktree management, tool trace store, and subsystem container (`hook_reg`, `mcp_mgr`, `plugin_mgr`, `provider_config`) | **Low (God Object)** — conflates IPC transport, process/terminal orchestration, VCS worktrees, and DI container. |
| `src/swarm.zig` | 619 | Scriptable CLI swarm commands (`spawn`, `send`, `ls`, `read`, `wait`, `stop`) and target session/bus resolution | **Medium** — clean CLI formatting, but duplicates headless peer spawning from `hub.zig`. |
| `src/provider.zig` | 1,230 | HTTP/SSE client for OpenAI Chat Completions and Azure Foundry Responses API, SSE accumulation, cancellation racing, HTTP error formatting | **High** — focused on wire protocol, though with provider-specific heuristics hardcoded inline (`gpt-6`, `.azure.com`, `opencode.ai`). |
| `src/tools.zig` | 447 | Built-in tool definitions (`builtin_tool_defs`, `peer_tool_defs`) and local execution (`read_file`, `write_file`, `edit_file`, `list_files`, `grep`, `bash`) | **Medium–High** — clean, except `read_file` reaches into `config.readBuiltinSkill` and `peer_tool_defs` live here while their handlers live in `agent.zig`. |
| `src/hooks.zig` | 408 | Lifecycle hook registry and dispatch pipeline (shell → RPC plugin → native hooks) | **High** — well-isolated, zero internal imports; minor pipe deadlock risk in `runShellHook`. |
| `src/approvals.zig` | 1,190 | Risk classification for file edits and bash commands (workspace boundary, symlink resolution, shell construct parser, allowlist matching) | **High** — zero internal imports, pure policy engine, heavily tested. |
| `src/mcp.zig` | 1,106 | MCP client over stdio and HTTP/SSE, tool/resource/prompt discovery and meta-tools | **High** — clean boundary (only imports `types.zig`). |
| `src/plugins.zig` | 1,960 | Built-in/manifest/RPC plugin lifecycle, NDJSON-RPC 2.0 bidirectional bridge, `config.json` manifest parsing, tool provider registry, peer profiles, plugin skills | **Low–Medium** — mixes RPC transport, plugin registry, `config.json` parsing, and built-in tool dispatch (`core-tools` / `peers`). |
| `src/plugin_install.zig` | 976 | Safe offline plugin installation/removal/listing (`badger plugin add|remove|list`) via local copy, symlink, or shallow git fetch | **High** — zero internal imports, clean arena-based design, strong safety invariants. |
| `src/ui.zig` | 342 | Thread-safe `UiHost` for plugin statuses, widgets, and pluggable `UiBackend` dialog callbacks | **High** — zero internal imports, clean inversion of control. |
| `src/config.zig` | 1,347 | `config.json` load/merge/save, per-workspace `approvals.json`, MCP config upsert, `AGENTS.md`/`BADGER.md`, `SKILL.md` discovery & workspace file scanning | **Medium** — accumulates unrelated filesystem utilities (`scanWorkspaceFiles`) and splits `config.json` ownership with `plugins.zig`. |
| `src/auth.zig` | 629 | Credential storage (macOS Keychain, Linux Secret Service, `~/.badger/auth.json`) and OpenRouter OAuth 2.0 PKCE flow | **High** — zero internal imports, well-contained. |
| `src/session.zig` | 368 | Session ID generation, per-agent JSONL message persistence, and shared `room.jsonl` persistence | **High** (in scope), **Low** (in persistence implementation — full-file rewrite on append). |
| `src/markdown.zig` | 494 | Streaming line-buffered ANSI Markdown renderer and terminal color palette | **High** — clean, only imports `markdown_table.zig`. |
| `src/markdown_table.zig` | 451 | Terminal-width-aware box-drawing Markdown table layout and stacked fallback | **High** — zero internal imports. |

---

## 5. Dependency and Coupling Analysis

### Static Fan-In / Fan-Out Matrix (Internal `src/*.zig` Imports)

| Module | Fan-Out (imports) | Fan-In (imported by) | Architectural Role |
|---|---:|---:|---|
| `types.zig` | 0 | 9 | Shared kernel (appropriate) |
| `ui.zig` | 0 | 2 | Clean leaf abstraction |
| `hooks.zig` | 0 | 4 | Clean leaf abstraction |
| `approvals.zig` | 0 | 1 (+ `main`) | Clean leaf policy engine |
| `auth.zig` | 0 | 1 (+ `main`) | Clean leaf infrastructure |
| `plugin_install.zig` | 0 | 0 (+ `main`) | Completely isolated subcommand |
| `markdown_table.zig` | 0 | 1 | Clean leaf renderer |
| `markdown.zig` | 1 | 1 | Clean presentation layer |
| `session.zig` | 1 | 4 | Core persistence |
| `provider.zig` | 1 | 1 | Core LLM client |
| `mcp.zig` | 1 | 3 (+ `agent` test) | Core protocol client |
| `config.zig` | 1 | 3 (+ `main`) | Shared configuration |
| `tools.zig` | 2 | 2 | Tool execution |
| `swarm.zig` | 3 | 0 (+ `main`) | CLI swarm facade |
| `hub.zig` | 5 | 3 (+ `main`) | **Coupling hotspot** |
| `plugins.zig` | 6 | 3 (+ `main`) | **Coupling hotspot** |
| `agent.zig` | 7 (5 top + 2 inline) | 1 (+ `main`) | Core orchestrator |
| `cli.zig` | 12 (11 top + 1 inline) | 0 (+ `main`) | **Extreme fan-out god module** |

### Key Structural Observations
- **No static circular dependencies:** Zig's `@import` graph is a strict DAG. However, **hidden runtime coupling** replaces static cycles:
  - `agent.zig` avoids importing `hooks.zig` and `plugins.zig` at file top-level, instead embedding `@import("hooks.zig")` at lines 137, 301, 333, 368, 527 and `@import("plugins.zig")` at line 381. Similarly, `cli.zig` embeds `@import("plugins.zig")` at line 4883 (in a test).
  - `Agent` registers itself back into `hub.plugin_mgr` via a type-erased `?*anyopaque` callback (`bindToolProviderHandler("peers", self, callPeerToolProvider)`) on every turn (`agent.zig:182-183`), creating a runtime bidirectional dependency between `Agent` and `PluginManager`.
- **Law of Demeter violations through `AgentHub`:** `Agent` and `CliContext` routinely reach through `hub` to mutate subsystems (`self.hub.hook_reg.dispatch`, `self.hub.plugin_mgr.tryCallTool`, `cli.hub.plugin_mgr.ui_host.setBackend`, `cli.hub.mcp_mgr...`). `AgentHub` is simultaneously a domain object (IPC bus) and a mutable service locator.
- **Inconsistent dependency inversion:** `ui.zig` (`UiBackend`) and `agent.zig` (`AgentCallbacks`) use clean callback structs for inversion of control, whereas `agent.zig` directly calls `provider.streamCompletion` and `session.appendMessage` with no injectable seam, limiting unit testability of the agent loop without real HTTP sockets or `.badger/sessions/` disk writes.

---

## 6. Findings Ordered by Severity

> Each finding is explicitly labeled as either an **Actual Defect** (bug, race condition, security exposure, or broken invariant in current code) or an **Architectural Trade-off / Structural Weakness** (design issue that harms maintainability, extensibility, or reliability over time).

---

### [ARCH-01] Divergent Peer-Spawning Paths Leak API Keys in Process `argv` and Break Worktree Bus Paths

- **Category:** Actual Defect (Security + Functional Bug) & Structural Duplication
- **Severity:** Critical
- **Confidence:** High
- **Affected files and lines:**
  - `src/swarm.zig:147-191` (`cmdSpawn`)
  - `src/hub.zig:642-770` (`AgentHub.spawnPeerProcess`)
- **Description of current implementation:**
  Peer spawning is implemented in three separate code paths:
  1. `swarm.zig:147-191` (headless `badger spawn`): builds `badger peer` argv, passes `--bus bus_arg`, `--session`, `--api-version`, `--skill`, AND **`--api-key <key>`** (`swarm.zig:168-171`).
  2. `hub.zig:642-736` (interactive pane `spawnPeerProcess`): builds `badger` argv, passes `--bus bus_arg`, `--session`, `--api-version`, omits `--api-key` and `--skill`.
  3. `hub.zig:738-770` (headless `spawnPeerProcess`): builds `badger peer` argv, passes **`--bus self.bus_dir`** (`hub.zig:742`) instead of the resolved `bus_arg` computed at `hub.zig:628`, and omits `--session`, `--api-version`, and `--api-key`.
- **Why it is problematic:**
  1. **Credential exposure:** Passing `--api-key` on the command line in `swarm.zig:168-171` exposes the secret in `ps aux`, `/proc/<pid>/cmdline`, and process audit logs to any local user/tool on the host.
  2. **Broken worktree IPC in headless `spawn_agent`:** When an agent calls `spawn_agent` with `worktree: true` in headless mode (`hub.zig:738-766`), the child runs with `.cwd = .{ .path = w.path }` (inside `.badger/sessions/<sid>/worktrees/<peer>`), but receives the relative `self.bus_dir` (`.badger/sessions/<sid>/bus`) instead of `bus_arg` (the canonicalized absolute path). The peer writes its registration and polls its inbox under a nested worktree path instead of the shared bus.
  3. **Feature drift:** Missing `--session` in `hub.zig:738-758` means headless peers spawned via `spawn_agent` have `hub.session_id == ""` and never persist private transcripts or `room.jsonl` entries; missing `--api-version` breaks Azure OpenAI deployments.
- **Concrete execution flow:**
  `badger ask "spawn a reviewer in a worktree"` → `agent.tryExecPeerTool("spawn_agent")` with `worktree: true` → `hub.spawnPeerProcess` (`spawn_mode == .headless`) → computes `bus_arg` (real path) at line 628 → ignores `bus_arg` at line 742 and spawns `badger peer --bus .badger/sessions/s-.../bus` with `cwd = <repo>/.badger/sessions/s-.../worktrees/reviewer` → child creates a separate bus inside the worktree and never sees messages from `main`.
- **Consequences if left unchanged:** Silent failure of headless worktree peers, broken Azure Foundry peers, and API key leakage on multi-user or monitored systems.
- **Recommended architectural direction:**
  Extract a single `PeerSpawnSpec` / `buildPeerCommand` abstraction owned by a dedicated process-launcher module. Pass secrets via inherited environment (or keychain/auth file resolution in the child), never via CLI `argv`. Ensure both `swarm.cmdSpawn` and `spawn_agent` go through the same builder.
- **Recommended remediation strategy:**
  1. **Fix the immediate security & path bugs first:** In `swarm.zig:168-171`, stop appending `--api-key` to `argv`; instead pass the key via the child's environment (or let the child resolve it via `auth.loadApiKey` / existing env vars). In `hub.zig:742`, replace `self.bus_dir` with `bus_arg` and forward `--session` and `--api-version`.
  2. **Extract a unified `PeerSpawnSpec` + `buildPeerArgv` helper** (initially in `hub.zig`, later moved to `peer_launcher.zig` in ARCH-04) that takes `{ exe, name, bus_dir, session_id, provider_config, system_prompt, skills, mode }` and is called by both `hub.spawnPeerProcess` (interactive + headless) and `swarm.cmdSpawn`.
  3. **Verify:** Add unit tests asserting that (a) `buildPeerArgv` never emits `--api-key`, (b) worktree spawns always emit an absolute `--bus` path, and (c) `--session` and `--api-version` are preserved in both headless and interactive modes.
- **Estimated remediation complexity:** Small

---

### [ARCH-02] Non-Atomic $O(N^2)$ File Rewrite in `session.zig` Causes Multi-Process Race Conditions and Duplicated Room Persistence

- **Category:** Actual Defect (Data Loss / Race Condition + Performance) & Logic Duplication
- **Severity:** High
- **Confidence:** High
- **Affected files and lines:**
  - `src/session.zig:55-88` (`appendRoomMessage`)
  - `src/session.zig:127-198` (`appendMessage`, `appendLineToFile`)
  - `src/agent.zig:652-687` (`appendRoomViaBus`)
  - `src/hub.zig:837-842` (`recordPeerMessage`)
- **Description of current implementation:**
  `session.appendLineToFile` (`session.zig:185-198`) appends a single JSONL line by reading the entire file into memory (up to 8 MiB), allocating a new `e.len + line.len` buffer, copying both, and overwriting the file with `Io.Dir.cwd().writeFile`. Meanwhile, `agent.zig:652-687` (`appendRoomViaBus`) reimplements `room.jsonl` JSON serialization from scratch, guesses the room path via `std.mem.endsWith(u8, bus_dir, "/bus")`, opens the file with `.read_write`, and writes at `f.stat(io).size` via `writePositionalAll` (also non-atomic across processes).
- **Why it is problematic:**
  1. **Lost-update race condition:** Multiple sibling peer processes and the main process concurrently append to the same `room.jsonl` (`hub.recordPeerMessage` calls `session.appendRoomMessage`; `runPeerProcess` calls `appendRoomViaBus`). Two concurrent read-modify-write cycles will silently overwrite each other's messages; a crash mid-overwrite truncates the entire transcript.
  2. **Quadratic I/O and memory:** A 1,000-message session performs ~1,000 full-file reads and writes, allocating and copying megabytes on every single tool call or message.
  3. **Duplicated schema and brittle path resolution:** `room.jsonl` formatting is duplicated between `session.zig` and `agent.zig`, and `appendRoomViaBus` breaks if a custom `--bus` directory does not literally end in `"/bus"`.
- **Concrete execution flow:**
  Peer A and Peer B finish turns simultaneously: Peer A calls `hub.sendMessage` → `session.appendRoomMessage` (reads `room.jsonl`, buffers 50 KB) while Peer B calls `appendRoomViaBus` (writes at offset 50 KB); Peer A then overwrites `room.jsonl` with its stale 50 KB + A's line, silently erasing Peer B's entry.
- **Consequences if left unchanged:** Silent transcript corruption/data loss in multi-agent swarms and degrading turn latency in long sessions.
- **Recommended architectural direction:**
  Use OS-level `O_APPEND` file writes (`openFile`/`createFile` with append semantics) inside a single `SessionStore` helper in `session.zig` that accepts an explicit session root path (eliminating `appendRoomViaBus` and the `"/bus"` suffix hack).
- **Recommended remediation strategy:**
  1. **Replace `appendLineToFile` (`session.zig:185-198`):** Open/create the target file with POSIX `O_APPEND` (e.g., via `std.posix.open` with `.APPEND = true, .CREAT = true` or `Io.File` append mode) and write the complete serialized line (including trailing `\n`) in a single `write` call so POSIX guarantees atomic per-line appends up to `PIPE_BUF` / filesystem block boundaries without reading the existing file.
  2. **Consolidate room persistence:** Add `session.appendRoomMessageAt(gpa, io, session_root, from, to, body)` in `session.zig`, pass the explicit session root (or `session_id`) into `AgentHub` / `runPeerProcess`, and delete `agent.appendRoomViaBus` (`agent.zig:652-687`).
  3. **Verify:** Add a multi-threaded / multi-process concurrency test that spawns concurrent writers appending 100+ lines each to `room.jsonl` and asserts zero lost lines and valid JSON on every line.
- **Estimated remediation complexity:** Small

---

### [ARCH-03] `src/cli.zig` Is a 6,499-LOC God Module Fusing 10+ Responsibilities

- **Category:** Architectural Structural Weakness
- **Severity:** High
- **Confidence:** High
- **Affected files and lines:**
  - `src/cli.zig:1-6499` (`CliContext` at lines 16-175; 12 module imports; ~30.5% of the entire repository)
- **Description of current implementation:**
  `src/cli.zig` and its 50-field `CliContext` struct simultaneously own:
  1. Non-interactive `ask` runner + JSON / NDJSON (`--stream-json`) serialization (`cli.zig:863-966`).
  2. Interactive REPL loop and turn lifecycle (`cli.zig:994-1240`).
  3. Session switching (`/new`, `/resume` picker, `switchSession`) (`cli.zig:1242-1333`).
  4. All 17 slash commands (`/model`, `/provider`, `/login`, `/approvals`, `/agents`, `/plugins`, `/skills`, `/mcp`, `/reload`, etc.) (`cli.zig:1334-1814`).
  5. Raw-mode TTY input editor, escape sequence decoding, bracketed paste, and `@`/`$`/`/` autocomplete cards (`cli.zig:1870-2270`, `2918-2975`).
  6. Clipboard/file image attachment (`cli.zig:2273-2425`).
  7. Terminal size detection, UTF-8 display width, wrapping, and inline prompt resize/reflow math (`cli.zig:2436-3090`).
  8. Interactive approval card rendering and modal TTY handoff (`cli.zig:3300-3457`).
  9. Provider/model hot-swap & OAuth/API-key login wizards (`cli.zig:3520-3700+`).
  10. Background `watchWorkingInput` thread and queued-input management (`cli.zig:5694+`).
- **Why it is problematic:**
  - **Extreme fan-out (12 imports):** Almost any change anywhere in the codebase (`types`, `agent`, `hub`, `session`, `hooks`, `approvals`, `config`, `auth`, `ui`, `mcp`, `plugins`, `markdown`) ripples into `cli.zig`.
  - **Tangled state & locking:** `out_mutex` guards unrelated concerns (stdout writes, `pending_events`, `working_draft`, `queued_input`, `approval_overlay`, `prompt_row_widths`, `renderer`), making lock ordering and modal transitions fragile (as evidenced by `approval_active` spin-wait loops in `watchWorkingInput` at `cli.zig:5697, 5728`).
  - **Poor navigability and high regression risk:** Fixing terminal resize reflow or slash command behavior requires navigating 6.5k lines of interleaved UI, business logic, and OS `termios` calls.
- **Concrete example:**
  `CliContext` directly owns `owned_cfg_strings` (an ad-hoc string arena for hot-swapped provider configs, `cli.zig:22, 115-120`), `approval_policy` (`cli.zig:33`), `workspace_files` (`cli.zig:23`), `skills` (`cli.zig:24`), and `prompt_row_widths` (`cli.zig:58`) — mixing configuration memory management, security policy, and terminal cursor geometry in the same struct.
- **Consequences if left unchanged:** Every new interactive feature (e.g., new slash command, UI widget, provider wizard) further bloats `cli.zig`, increases merge conflicts, and risks regressions in raw-mode TTY handling.
- **Recommended architectural direction:**
  Split `cli.zig` along its natural responsibility boundaries into cohesive modules:
  - `terminal/` (raw-mode input, composer layout/reflow, modal cards, `UiBackend` implementation)
  - `commands.zig` (slash-command router and handlers, operating on a small `SessionController` interface)
  - `output.zig` (transcript/tool-block formatting and `--json`/`--stream-json` emitters)
  - Keep `cli.zig` as a thin interactive/headless session driver.
- **Recommended remediation strategy:**
  Decompose incrementally in 4 behavior-preserving PRs (moving existing unit tests alongside each extracted module):
  1. **Extract `src/output.zig`:** Move `writeToolCallBlock`, `buildToolContentLines`, `sanitizeTerminalText`, `runAsk` JSON/NDJSON emitters, and `printRecentDetails` (pure formatting with minimal state).
  2. **Extract `src/tty/composer.zig` & `src/tty/input.zig`:** Move `TerminalSize`, `wrapTextUtf8`, `layoutComposerText`, `renderInlinePromptAtSizeLocked`, `readInlineInputTty`, `watchWorkingInput`, and clipboard image helpers into a dedicated `TerminalUi` struct that owns `out_mutex`, `termios`, and prompt geometry.
  3. **Extract `src/tty/modals.zig`:** Move approval cards, `UiBackend` callbacks (`uiConfirmTty`, `uiSelectTty`, `uiInputTty`, `uiCustomCardTty`), and replace the `approval_active` spin-wait polling with an explicit `Io.Event` / condition handoff.
  4. **Extract `src/commands.zig`:** Move `handleSlashCommand`, `SLASH_COMMANDS`, session switching (`/new`, `/resume`), provider/model hot-swap, and MCP/`/login` wizards.
  5. **Verify:** Run `zig build test` and `tests/idle_composer_resize.py` after every extraction step to guard against terminal reflow regressions.
- **Estimated remediation complexity:** Large

---

### [ARCH-04] `AgentHub` Conflates IPC Bus, Process/Terminal Spawner, Git Worktrees, and Service Locator

- **Category:** Architectural Structural Weakness
- **Severity:** High
- **Confidence:** High
- **Affected files and lines:**
  - `src/hub.zig:75-146` (git worktree management)
  - `src/hub.zig:165-207` (`SpawnMode`, `AgentHub` struct)
  - `src/hub.zig:600-771` (12-terminal process spawning)
  - `src/main.zig:501-518` (dummy subsystem instantiation for `ls`/`send`/`read`/`wait`/`stop`)
- **Description of current implementation:**
  `AgentHub` requires `self_exe`, `provider_config`, `*HookRegistry`, `*McpManager`, and `*PluginManager` in `AgentHub.init` (`hub.zig:208-238`), even though core IPC bus operations (`listPeers`, `readMessages`, `registerPeer`, `publishEvent`, `pollEvents`, `signalShutdown`) only need `bus_dir` and `io`.
- **Why it is problematic:**
  1. **Forced dummy dependencies:** In `main.zig:501-518`, simple CLI inspection commands (`badger ls`, `read`, `wait`, `stop`, `send`) must allocate and initialize empty `HookRegistry`, `McpManager`, `PluginManager`, and a fake `dummy_cfg: ProviderConfig` just to instantiate `AgentHub`.
  2. **Hidden service locator:** `Agent` receives `*AgentHub` (`agent.zig:29`) and reaches through it to access `hook_reg`, `plugin_mgr`, and `mcp_mgr`. This hides `Agent`'s true dependencies and prevents testing `Agent` without creating a real filesystem bus directory (`/tmp/badger-agent-test-bus` in `agent.zig:714`).
  3. **Low cohesion:** AppleScript escaping for iTerm/Terminal.app, tmux tiling, git worktree CLI calls, tool trace storage, and directory polling are all fused into one 1,263-line file.
- **Concrete example:**
  `src/agent.zig:695-734` (a unit test for cancelling a turn with an image attachment) must instantiate `HookRegistry`, `McpManager`, `PluginManager`, and create `/tmp/badger-agent-test-bus` on disk solely because `Agent.init` requires `*AgentHub`.
- **Consequences if left unchanged:** Every new subsystem added to the agent runtime gets attached to `AgentHub`, increasing coupling across `main`, `swarm`, `agent`, and `cli`, and making unit testing progressively heavier.
- **Recommended architectural direction:**
  Decompose `hub.zig` into:
  - `IpcBus` (pure filesystem bus: `peers/`, `inbox/`, `events/`, `shutdown`, watcher thread — zero knowledge of providers, hooks, MCP, or plugins).
  - `PeerLauncher` (process spawning, terminal emulator dispatch, and git worktree management).
  - Pass `HookRegistry`, `McpManager`, `PluginManager`, and `IpcBus` explicitly (or via a dedicated `RuntimeContext`) to `Agent`.
- **Recommended remediation strategy:**
  1. **Extract `src/ipc_bus.zig` (`IpcBus`):** Move `peers/`, `inbox/`, `events/`, `shutdown`, `watcherLoop`, and `traces` into `IpcBus.init(gpa, io, bus_dir, session_id, cwd)` with zero references to `ProviderConfig`, `HookRegistry`, `McpManager`, or `PluginManager`.
  2. **Switch `swarm.zig` & `main.zig:501-518` to `IpcBus`:** Delete the dummy `HookRegistry`, `McpManager`, `PluginManager`, and `dummy_cfg` allocations in `main.zig`.
  3. **Extract `src/peer_launcher.zig` (`PeerLauncher`):** Move `SpawnMode`, `createWorktree`/`removeWorktree`, terminal emulator dispatch, and `spawnPeerProcess` (unified via ARCH-01).
  4. **Introduce `RuntimeContext` (or explicit fields on `Agent`):** Pass `bus: *IpcBus`, `launcher: ?*PeerLauncher`, `hooks: *HookRegistry`, `plugins: *PluginManager`, `mcp: *McpManager` directly to `Agent.init`, removing all `self.hub.<subsystem>` Law-of-Demeter chains.
  5. **Verify:** Update `agent.zig` tests to instantiate `Agent` without creating a filesystem bus when peer tools are unused, and run `zig build test`.
- **Estimated remediation complexity:** Medium

---

### [ARCH-05] Split Ownership of `config.json` Between `src/config.zig` and `src/plugins.zig`

- **Category:** Architectural Structural Weakness
- **Severity:** High
- **Confidence:** High
- **Affected files and lines:**
  - `src/config.zig:83-168` (`loadUserConfig`, `parseConfigJson`)
  - `src/config.zig:207-312` (`writeGlobalConfigFile`, `writeUnmanagedConfigFields`)
  - `src/config.zig:967-1050` (`upsertMcpServerInConfig`)
  - `src/plugins.zig:660-686` (`PluginManager.loadAll` reading `.badger/config.json` and `~/.badger/config.json`)
  - `src/plugins.zig:736-890` (`parseManifestJson`, `registerManifestFeatures`)
- **Description of current implementation:**
  The same JSON files (`~/.badger/config.json` and `.badger/config.json`) are parsed independently by two modules with overlapping and diverging merge rules:
  - `config.zig` parses `provider`, `base_url`, `model`, `api_version`, `approvals`, `approval_mode`, `allowed_commands`, and `providers` (global first, then project overrides global: `config.zig:95-99`).
  - `plugins.zig` parses `disabled_plugins`, `hooks`, `peer_profiles`, `mcp_servers`, and `skills` from the exact same files (project first, then global: `plugins.zig:668-683`).
  - Because `config.zig` doesn't model the fields owned by `plugins.zig`, `writeGlobalConfigFile` must re-read `config.json` from disk mid-serialization (`writeUnmanagedConfigFields`, `config.zig:291-312`) and splice back every key not in a hardcoded `managed` list.
- **Why it is problematic:**
  1. **Fragile schema evolution:** Adding any new top-level key to `config.zig` without updating the hardcoded `managed` array at `config.zig:304` causes duplicate JSON keys to be written on save.
  2. **Reversed precedence order:** `config.zig` loads global then project (project wins), while `plugins.zig` loads project then global (so `hooks` and `mcp_servers` from both accumulate in project-first order, and duplicate MCP server names are not deduplicated).
  3. **Double disk I/O & JSON parsing** on every startup (and triple on every save).
- **Concrete execution flow:**
  User runs `/model gpt-4o` → `cli.zig:3531` → `config.saveGlobalConfig` → reads `~/.badger/config.json` (`mergeConfigFile`) → mutates `UserConfig` → calls `writeGlobalConfigFile` → re-reads `~/.badger/config.json` a second time inside `writeUnmanagedConfigFields` to preserve `mcp_servers`/`hooks`/`disabled_plugins`.
- **Consequences if left unchanged:** High risk of silent config corruption, duplicate JSON keys, or clobbered settings whenever new config options are introduced.
- **Recommended architectural direction:**
  Establish `config.zig` as the single owner of `config.json` loading, precedence merging, and persistence. Have `config.zig` expose parsed `HookConfig`, `McpServerConfig`, `PeerProfileConfig`, and `disabled_plugins` slices to `PluginManager` rather than having `PluginManager` open and parse `config.json` directly.
- **Recommended remediation strategy:**
  1. **Extend `UserConfig` in `src/config.zig`:** Add typed fields for `disabled_plugins`, `hooks`, `peer_profiles`, `mcp_servers`, and `skills` (plus an optional `extra_fields` map only for unknown third-party keys if forward compatibility is desired).
  2. **Define explicit merge rules in `config.loadUserConfig`:** Load global (`~/.badger/config.json`) then project (`.badger/config.json`) once, deduplicating `mcp_servers` and `peer_profiles` by `name` (project wins) and concatenating `hooks` / `disabled_plugins` deterministically.
  3. **Remove `config.json` I/O from `plugins.zig`:** Change `PluginManager.loadAll` to accept `*const config.UserConfig` for config-declared hooks/MCP/profiles/disabled plugins, keeping `plugins.zig` responsible only for `*/plugins/*/plugin.json` manifests and RPC processes.
  4. **Delete `writeUnmanagedConfigFields` (`config.zig:291-312`):** Serialize the full `UserConfig` directly in `writeGlobalConfigFile` without re-reading disk.
  5. **Verify:** Add round-trip config save/load tests verifying that saving `/model` or `/mcp add` preserves `hooks`, `disabled_plugins`, and `peer_profiles` with zero duplicate JSON keys and correct project-over-global precedence.
- **Estimated remediation complexity:** Medium

---

### [ARCH-06] Unbounded Bus Event Files and `seen_events` Growth, Plus Hardcoded `"main"` Assumption in `AgentHub.pollEvents`

- **Category:** Actual Defect (Resource Leak + Logic Bug)
- **Severity:** Medium
- **Confidence:** High
- **Affected files and lines:**
  - `src/hub.zig:202` (`seen_events: std.StringHashMapUnmanaged(void)`)
  - `src/hub.zig:340-414` (`pollEvents`)
  - `src/hub.zig:416-452` (`publishEvent`)
- **Description of current implementation:**
  Every tool call, message, and spawn writes a new JSON file into `<bus>/events/`. `watcherLoop` calls `pollEvents()` every 80 ms, which iterates the entire `<bus>/events/` directory, skips filenames already in `seen_events`, and inserts every new filename into `seen_events`. Event files are never pruned or rotated, and `seen_events` is never bounded. Additionally, line 397 checks:
  ```zig
  if (std.mem.eql(u8, kind, "tool") and !std.mem.eql(u8, agent, "main"))
  ```
- **Why it is problematic:**
  1. **Unbounded $O(E)$ directory scans every 80 ms and unbounded memory:** In a long multi-peer session with hundreds or thousands of tool calls, `events/` accumulates thousands of files, causing `readdir` + `seen_events` lookups to run 12.5 times per second indefinitely.
  2. **Hardcoded `"main"` peer name:** If a user starts an interactive session with `badger --name lead`, `pollEvents` treats `"lead"` as a remote peer and double-records every local tool trace into `hub.traces` (once in `agent.zig:270`, and again in `hub.zig:399`).
- **Concrete example:**
  Run `badger --name orchestrator` and execute `read_file`: `agent.zig:270` calls `hub.recordTrace("orchestrator", ...)`, line 272 publishes a `"tool"` event, and 80 ms later `watcherLoop` reads the event, sees `!std.mem.eql(u8, "orchestrator", "main")`, and calls `hub.recordTrace` a second time.
- **Consequences if left unchanged:** Steadily increasing CPU/I/O overhead in long sessions and duplicate `/detail` / `Ctrl+O` entries for non-`"main"` interactive sessions.
- **Recommended architectural direction:**
  Store the local agent's name on the watcher/bus instead of hardcoding `"main"`. Replace per-event files with a single append-only NDJSON `events.jsonl` read by byte offset (eliminating `seen_events` and directory scans completely).
- **Recommended remediation strategy:**
  1. **Fix local-agent filtering immediately:** Pass `local_agent_name: []const u8` into `startEventWatcher` (stored on the watcher) and replace `!std.mem.eql(u8, agent, "main")` at `hub.zig:397` with `!std.mem.eql(u8, agent, self.local_agent_name)`.
  2. **Migrate event transport to `events.jsonl`:** Append each event as a single NDJSON line to `<bus>/events.jsonl` using the `O_APPEND` helper from ARCH-02. In `pollEvents`, seek to `self.events_offset: u64`, read newly appended complete lines, advance `events_offset`, and remove `seen_events` and the `<bus>/events/` directory scan.
  3. **Verify:** Add unit tests covering (a) non-`"main"` interactive agent names recording each tool trace exactly once, and (b) incremental offset tailing across partial writes and 1,000+ events without growing memory.
- **Estimated remediation complexity:** Small

---

### [ARCH-07] Potential Subprocess Pipe Deadlock in `HookRegistry.runShellHook`

- **Category:** Actual Defect (Concurrency / I/O Deadlock)
- **Severity:** Medium
- **Confidence:** High
- **Affected files and lines:**
  - `src/hooks.zig:242-270` (`runShellHook`)
- **Description of current implementation:**
  `runShellHook` spawns `/bin/sh -c <command>` with `.stdin = .pipe, .stdout = .pipe, .stderr = .pipe` (`hooks.zig:243-248`), writes `stdin_json` and closes stdin, then reads `child.stdout` to EOF (`hooks.zig:260-267`) before calling `child.wait(self.io)`. `child.stderr` is **never read or closed**.
- **Why it is problematic:**
  On POSIX systems (macOS / Linux), pipe buffers are finite (typically 16–64 KiB). If a shell hook writes more than the OS pipe buffer size to `stderr` (e.g., verbose logging, stack trace, or linter output) before closing `stdout`, the child blocks forever on `write(2, ...)`, while `badger` blocks forever reading `stdout` — causing a permanent hang with no timeout.
- **Concrete execution flow:**
  A `post_tool` shell hook runs a formatter/linter that emits >64 KiB of warnings to `stderr` → child blocks on `stderr` write → `runShellHook` blocks on `freader.interface.streamRemaining` on `stdout` → agent turn hangs indefinitely.
- **Consequences if left unchanged:** Any noisy shell hook can freeze the agent turn with no timeout or recovery.
- **Recommended architectural direction:**
  Use `std.process.run` (as `tools.zig:382` does, which drains stdout/stderr concurrently and supports a timeout) or set `.stderr = .ignore` if stderr is intentionally discarded.
- **Recommended remediation strategy:**
  1. **Eliminate the unread stderr pipe:** In `hooks.zig:243-248`, set `.stderr = .ignore` (if hook stderr is not surfaced) OR spawn a concurrent drain / use `poll()` over both `stdout` and `stderr` fds with a bounded capture limit (e.g., 64 KiB) so the child can never block writing to stderr.
  2. **Add a bounded execution timeout:** Enforce a configurable hook timeout (e.g., 10–30 s) using `poll()` deadlines, killing the child process on expiry and returning an explicit timeout error/warning rather than hanging the turn indefinitely.
  3. **Verify:** Add a unit test in `hooks.zig` whose shell hook writes >128 KiB to `stderr` and then prints `{"decision":"allow"}` to `stdout`, asserting it completes quickly without deadlocking.
- **Estimated remediation complexity:** Small

---

### [ARCH-08] Per-Turn Mutable Handler Binding on Shared `PluginManager` Breaks Reentrancy and Leaks Ownership

- **Category:** Architectural Structural Weakness (Leaky Abstraction & Fragile Lifecycle)
- **Severity:** Medium
- **Confidence:** High
- **Affected files and lines:**
  - `src/agent.zig:182-183` (`bindToolProviderHandler("peers", self, callPeerToolProvider)`)
  - `src/plugins.zig:583-596` (`bindToolProviderHandler`), `620-623` (`registerBuiltins`)
  - `src/tools.zig:65-101` (`peer_tool_defs`)
- **Description of current implementation:**
  `tools.zig` defines the JSON schemas for peer tools (`peer_tool_defs`), `plugins.zig` registers `"peers"` as a built-in `ToolProvider` with `.call = null`, and `agent.zig` implements the actual peer tool handlers (`tryExecPeerTool`) and mutates `hub.plugin_mgr`'s provider table at the start/end of every `runTurnWithImages` call via `bindToolProviderHandler("peers", self, callPeerToolProvider)` / `defer bindToolProviderHandler("peers", null, null)`.
- **Why it is problematic:**
  1. **Scattered ownership across 3 modules:** Peer tool schemas live in `tools.zig`, registration lives in `plugins.zig`, and execution lives in `agent.zig`.
  2. **Non-reentrant / thread-unsafe:** `PluginManager.providers` has no mutex and only a single `ctx`/`call` slot per provider name. If two `Agent` instances ever share a `PluginManager` (e.g., in-process sub-agent or concurrent test), the second turn overwrites and then nulls out the first turn's handler.
  3. **Unnecessary indirection:** Routing `Agent`'s own built-in peer tools through `PluginManager` via type-erased `?*anyopaque` callbacks adds complexity without isolating anything.
- **Consequences if left unchanged:** Blocks in-process multi-agent concurrency and makes adding/modifying peer tools require edits across three modules.
- **Recommended architectural direction:**
  Give `Agent` a `ToolContext` passed at dispatch time (`tryCallTool(ctx, name, args)`), or separate built-in tool dispatch from external plugin tool dispatch while still allowing `PluginManager` to expose enable/disable flags cleanly.
- **Recommended remediation strategy:**
  1. **Pass execution context per call instead of mutating shared state:** Remove `bindToolProviderHandler` (`plugins.zig:583-596`) and the per-turn `defer bindToolProviderHandler` calls (`agent.zig:182-183`).
  2. **Co-locate peer tool definitions and dispatch:** Either move `peer_tool_defs` next to `tryExecPeerTool` (in a `peer_tools.zig` module or `agent.zig`) and dispatch built-in `"peers"` tools directly in `Agent` when `plugin_mgr.isEnabled("peers")` is true, or pass a per-call `ToolCallContext` struct into `PluginManager.tryCallTool`.
  3. **Verify:** Add a test running two `Agent` instances concurrently against the same `PluginManager` and confirm neither overwrites or clears the other's peer-tool dispatch.
- **Estimated remediation complexity:** Small

---

### [ARCH-09] Inconsistent Persistence & Atomic-Write Patterns Across `config.zig`, `auth.zig`, and `hub.zig`

- **Category:** Actual Defect (Non-Atomic Writes / Temp-File Collisions) & Pattern Inconsistency
- **Severity:** Medium
- **Confidence:** High
- **Affected files and lines:**
  - `src/config.zig:314-330` (`writeConfigFileAtomic`: timestamp + atomic seq + `0o600` + rename)
  - `src/config.zig:667-674` (`updatePwdApprovals`: fixed `"{s}.tmp"`, default permissions, rename)
  - `src/auth.zig:320-326` (`writeAuthMapFile`: direct truncating overwrite of `~/.badger/auth.json`, non-atomic)
  - `src/hub.zig:1064-1073` (`writeFileAtomic`: `"{s}.tmp.{pid}"`, no sequence number, fallback overwrite)
- **Description of current implementation:**
  Four separate file-persistence helpers exist across three modules with four different durability and concurrency guarantees:
  - `auth.zig:320` truncates `~/.badger/auth.json` in place — a crash or concurrent `badger login` can corrupt or zero out all saved credentials.
  - `config.zig:667` writes `~/.badger/approvals.json.tmp` with a fixed filename (despite the doc comment at line 538 claiming *"so parallel sessions do not clobber each other"*), meaning two parallel sessions saving approvals simultaneously race on the exact same `.tmp` file.
  - `hub.zig:1065` uses `.tmp.<pid>` without a counter, so two threads in the same process writing the same metadata path collide.
- **Consequences if left unchanged:** Intermittent `FileNotFound` errors on rename or corrupted `auth.json` / `approvals.json` under parallel sessions.
- **Recommended architectural direction:**
  Consolidate on a single `writeFileAtomic(gpa, io, path, data, mode)` utility (using `<pid>.<atomic_seq>` temp suffix) shared by `config.zig`, `auth.zig`, and `hub.zig`.
- **Recommended remediation strategy:**
  1. **Create `src/fs_atomic.zig`:** Implement `writeFileAtomic(gpa, io, path, data, mode: ?std.posix.mode_t)` that creates `<path>.tmp.<pid>.<atomic_seq>`, applies permissions (`0o600` for secrets/config), writes all bytes, `fsync`s (optional flag for critical state like `auth.json`), renames atomically over `path`, and unlinks the temp file on `errdefer`.
  2. **Replace all 4 ad-hoc writers:** Swap `config.writeConfigFileAtomic` (`config.zig:314`), `config.updatePwdApprovals` (`config.zig:667`), `auth.writeAuthMapFile` (`auth.zig:320`), and `hub.writeFileAtomic` (`hub.zig:1064`) to call `fs_atomic.writeFileAtomic`, removing the unsafe non-atomic fallback overwrite in `hub.zig:1071`.
  3. **Verify:** Add a concurrent write test hammering the same target file from multiple threads and asserting readers always observe valid complete JSON and zero temp files remain.
- **Estimated remediation complexity:** Small

---

### [ARCH-10] `provider.zig` Hardcodes Provider-Specific Heuristics and Recreates `std.http.Client` on Every Step

- **Category:** Architectural Trade-off / Extensibility Weakness
- **Severity:** Medium
- **Confidence:** High
- **Affected files and lines:**
  - `src/provider.zig:406-408` (`usesResponsesApi` restricted to `preset == .azure_foundry`)
  - `src/provider.zig:410-425` (`usesMaxCompletionTokens` substring/prefix matching on URL & model name)
  - `src/provider.zig:639-643` (`gpt-6` hardcoded `reasoning_effort: "none"`)
  - `src/provider.zig:782-837` (new `std.http.Client` with `.keep_alive = false` per call)
  - `src/types.zig:124-261` (`opencode_go_models` hardcoded list + `ProviderPreset` env lookup)
- **Description of current implementation:**
  1. `streamCompletionWithTokenParam` constructs and destroys a brand-new `std.http.Client` with `.keep_alive = false` on every single step of a multi-step tool loop (`provider.zig:782-783, 836`), forcing a fresh DNS lookup, TCP handshake, TLS handshake, and CA bundle initialization on every LLM round-trip.
  2. Wire-format decisions are scattered across `types.zig` and `provider.zig` via ad-hoc string checks: `usesResponsesApi` ignores `.api = .responses` unless `preset == .azure_foundry` (`provider.zig:407`); `gpt-6` injects `reasoning_effort: "none"` (`provider.zig:639`); `.azure.com` / `openrouter.ai` / `opencode.ai` substring checks are repeated in `usesMaxCompletionTokens`, `chatCompletionsUrl`, and `streamCompletionWithTokenParam`.
  3. `agent.zig` calls `provider.streamCompletion` directly as a free function, making it impossible to inject a mock provider in unit tests without spinning up a local TCP server.
- **Why it is problematic:**
  - Adds avoidable TLS/connection latency on every tool-calling step (especially noticeable over remote HTTPS endpoints with 10–25 steps).
  - Adding a new provider (e.g., native Anthropic Messages API or OpenAI Responses API) requires editing multiple switch/if chains across `types.zig`, `config.zig`, `provider.zig`, `main.zig`, and `cli.zig`.
- **Consequences if left unchanged:** Higher latency per multi-step turn and growing brittle model-name special cases.
- **Recommended architectural direction:**
  Introduce a `ProviderClient` struct (holding a reusable `std.http.Client` and an injectable transport/vtable for tests) and centralize provider capabilities (auth header style, API dialect, token param name) in a single `ProviderDialect` descriptor instead of scattered URL/model substring checks.
- **Recommended remediation strategy:**
  1. **Wrap HTTP state in `ProviderClient`:** Store a long-lived `std.http.Client` (with `.keep_alive = true` and proper `deinit`) on `ProviderClient`, owned by `Agent` (or `RuntimeContext`), so multi-step tool loops reuse TLS sessions.
  2. **Centralize provider rules into `ProviderDialect`:** Replace scattered `.azure.com` / `openrouter.ai` / `opencode.ai` / `gpt-6` checks in `provider.zig` and `types.zig` with a single `resolveDialect(cfg: ProviderConfig) ProviderDialect` function returning `{ api, auth_style, token_param, extra_headers, default_reasoning_effort }`. Respect explicit `cfg.api == .responses` regardless of preset.
  3. **Add a test seam:** Allow `ProviderClient` to accept an optional `stream_fn` callback (defaulting to the real HTTP/SSE implementation) so `agent.zig` turn-loop tests can run deterministically without real sockets.
  4. **Verify:** Add unit tests for `resolveDialect` across all presets + a mock-provider `Agent.runTurn` test covering tool calls, hooks, and cancellation.
- **Estimated remediation complexity:** Medium

---

### [ARCH-11] Flat `ParsedArgs` Struct and Overloaded Positional Arguments in `src/main.zig`

- **Category:** Architectural Structural Weakness
- **Severity:** Low
- **Confidence:** High
- **Affected files and lines:**
  - `src/main.zig:8-286` (`Mode`, `ParsedArgs`, `parseArgs`)
- **Description of current implementation:**
  `parseArgs` parses all 16 subcommands into a single flat `ParsedArgs` struct with 30 fields. Positional arguments are stored in generic `prompt: ?[]const u8` and `second_arg: ?[]const u8` fields that mean completely different things depending on `mode` (`peer` name for `spawn`/`wait`/`stop`, `to` + `body` for `send`, `provider` for `login`/`logout`, prompt text for `ask`/`interactive`). Meanwhile, `badger plugin` uses a completely separate, cleaner subcommand parser in `plugin_install.zig:103-139`.
- **Why it is problematic:**
  - Invalid flag combinations (e.g., `badger ls --model foo --clean`) are silently accepted.
  - Adding a subcommand or positional argument risks colliding with another mode's flag parsing.
  - Duplicated default system prompt exists between `main.zig:693-699` and `agent.zig:60-66` (already slightly diverged in wording).
- **Consequences if left unchanged:** Subtle CLI UX bugs and growing maintenance cost as new subcommands are added.
- **Recommended architectural direction:**
  Model `ParsedArgs` as a tagged union per subcommand (matching the clean pattern already used in `plugin_install.zig`) and extract a single `defaultSystemPrompt` helper in `agent.zig`.
- **Recommended remediation strategy:**
  1. **Define `const Command = union(enum)` in `src/cli_args.zig` (or `src/main.zig`):** Group shared runtime flags into a `RuntimeOptions` struct used only by `interactive`, `ask`, `peer`, and `spawn`, while giving `ls`, `send`, `read`, `wait`, `stop`, `login`, `logout`, `sessions`, and `skills` their own minimal payloads.
  2. **Reject invalid flags per subcommand:** Return a clear usage error when an unsupported flag is passed to a lightweight subcommand (e.g., `badger ls --model foo`).
  3. **Deduplicate default system prompt:** Delete the copy in `main.zig:693-699` and reference a single `pub const default_system_prompt` exported from `agent.zig`.
  4. **Verify:** Add table-driven parser tests in `main.zig` covering valid and invalid flag combinations for each subcommand.
- **Estimated remediation complexity:** Small

---

### [ARCH-12] Minor Cross-Module Duplication & Boundary Leaks (`tools.zig`, `config.zig`, `root.zig`, `auth.zig`)

- **Category:** Architectural Trade-off / Minor Defects
- **Severity:** Low
- **Confidence:** High
- **Affected files and lines:**
  - `src/tools.zig:156-165` (`execReadFile` calls `config.readBuiltinSkill(path)` twice; couples `tools.zig` to `config.zig`)
  - `src/tools.zig:267-273` vs `src/config.zig:873-883` (duplicated `shouldSkipDir` with diverging ignore lists: `.badger`, `.zagent`, `dist`, `.next` skipped in `config.zig` but not in `tools.zig`)
  - `src/auth.zig:101` (passes `api_key` on `security add-generic-password -w <api_key>` argv on macOS, briefly visible in process list)
  - `src/root.zig:19-37` (`markdown_table.zig` omitted from explicit `test` block reference)
  - `build.zig.zon:12` (`"0.0.0"`) vs `src/main.zig:6`, `src/provider.zig:822`, `src/mcp.zig:135`, `src/plugins.zig:608` (`"0.1.0"`)
- **Why it is problematic:**
  - Duplicated ignore lists cause `list_files` and `@` autocomplete to disagree on workspace files.
  - Virtual skill URIs are intercepted in **two different places**: `plugin://` in `plugins.zig:632-656` and `builtin://` in `tools.zig:156-165`.
  - Hardcoded version strings drift across 4 files and disagree with `build.zig.zon`.
- **Recommended architectural direction:**
  Unify virtual skill URI resolution in one place, share a single `ignore_dirs` constant, define a single `pub const version` in `root.zig`/`build.zig` options, and reference `markdown_table` in `root.zig` tests.
- **Recommended remediation strategy:**
  1. **Single version source of truth:** Pass `version` from `build.zig.zon` into `build.zig` via `addOptions` (or a single `pub const version` in `root.zig`) and replace hardcoded `"0.1.0"` literals in `main.zig:6`, `provider.zig:822`, `mcp.zig:135`, and `plugins.zig:608`.
  2. **Unify directory ignore list & virtual skill URIs:** Export one `config.isIgnoredWorkspaceDir(name)` used by both `tools.zig` and `config.zig`, and resolve both `builtin://` and `plugin://` skill URIs in one skill-resolver hook/layer instead of splitting across `tools.zig` and `plugins.zig` (eliminating `tools.zig`'s import of `config.zig` and the duplicate `readBuiltinSkill` call at `tools.zig:156-165`).
  3. **Fix macOS Keychain secret passing & test coverage:** In `auth.zig:101`, pass the password via `security -i` stdin instead of `-w <api_key>` in `argv`; add `_ = @import("markdown_table.zig");` to `src/root.zig`'s `test` block.
  4. **Verify:** Run `zig build test` and confirm `markdown_table.zig` tests execute and `tools.zig` compiles without importing `config.zig`.
- **Estimated remediation complexity:** Small

---

## 7. Recommended Architectural Improvements

1. **Unify Peer Spawning & Eliminate CLI Secret Passing (addresses ARCH-01):**
   Create a single `PeerLauncher` module responsible for building peer commands, managing git worktrees, and dispatching to terminal emulators. Never pass `--api-key` in `argv`; rely on env vars or `auth.loadApiKey` in the child process. Always canonicalize `--bus` when launching into a worktree.
2. **Fix Multi-Process Persistence & Event Bus Storage (addresses ARCH-02, ARCH-06, ARCH-09):**
   - Switch `session.zig` JSONL appends to true `O_APPEND` writes and remove the duplicated `appendRoomViaBus` in `agent.zig`.
   - Replace per-file `<bus>/events/*.json` polling with an append-only `events.jsonl` tailed by byte offset.
   - Share one atomic-write helper (`<pid>.<seq>` temp file + rename) across `config.zig`, `auth.zig`, and `hub.zig`.
3. **Separate `IpcBus` from `RuntimeContext` (addresses ARCH-04, ARCH-08):**
   Strip `HookRegistry`, `McpManager`, `PluginManager`, and `ProviderConfig` out of `AgentHub` so `IpcBus` is a pure IPC transport. Pass dependencies explicitly into `Agent` and remove the per-turn `bindToolProviderHandler` mutation on `PluginManager`.
4. **Decompose `src/cli.zig` (addresses ARCH-03):**
   Extract terminal I/O & composer layout (`src/tty/`), slash commands (`src/commands.zig`), and output formatters (`src/output.zig`) so `cli.zig` becomes a thin coordinator (~500–800 LOC instead of 6,500 LOC).
5. **Single Schema Owner for `config.json` (addresses ARCH-05):**
   Make `config.zig` parse and own the full `config.json` schema (including `hooks`, `mcp_servers`, `peer_profiles`, `disabled_plugins`), removing `writeUnmanagedConfigFields` and direct `config.json` parsing from `plugins.zig`.
6. **Hardening & Testability (addresses ARCH-07, ARCH-10, ARCH-11, ARCH-12):**
   Fix `hooks.zig:runShellHook` stderr deadlock via `std.process.run` with timeout; wrap `provider.zig` in a reusable `ProviderClient` with connection pooling and an injectable transport seam; convert `main.zig`'s `ParsedArgs` to a per-subcommand tagged union.

---

## 8. Suggested Target Architecture

```mermaid
flowchart TB
    MAIN["src/main.zig<br/>Subcommand union parser &amp; composition root"]

    subgraph UILayer["CLI &amp; Terminal Layer"]
        CLI["cli.zig (thin driver)"]
        CMDS["commands.zig (slash commands)"]
        TTY["tty/ (raw input, composer, cards, UiBackend)"]
        OUT["output.zig (transcript, JSON/NDJSON, markdown)"]
    end

    subgraph Runtime["Agent Runtime"]
        AGENT["agent.zig (turn loop, injectable Provider &amp; Store)"]
        RT["RuntimeContext (Hooks, MCP, Plugins, Tools, IpcBus)"]
    end

    subgraph SwarmLayer["Multi-Process Swarm"]
        BUS["ipc_bus.zig (pure filesystem bus + offset-tailed events.jsonl)"]
        LAUNCH["peer_launcher.zig (unified spawn, terminals, worktrees)"]
        SWARM["swarm.zig (CLI swarm subcommands)"]
    end

    subgraph Capabilities["Capabilities"]
        PLUGINS["plugins.zig (manifest/RPC plugins only)"]
        PINST["plugin_install.zig"]
        TOOLS["tools.zig"]
        HOOKS["hooks.zig"]
        APPROVALS["approvals.zig"]
        MCP["mcp.zig"]
        UI["ui.zig"]
    end

    subgraph CoreInfra["Infrastructure"]
        PROVIDER["provider.zig (ProviderClient + dialect table)"]
        CONFIG["config.zig (sole owner of config.json, approvals.json, skills)"]
        AUTH["auth.zig"]
        SESSION["session.zig (O_APPEND JSONL store)"]
        FSUTIL["fs_atomic.zig (shared atomic write)"]
        TYPES["types.zig"]
    end

    MAIN --> CLI & SWARM & PINST & CONFIG & AUTH
    CLI --> CMDS & TTY & OUT & AGENT & RT
    CMDS --> RT & CONFIG & AUTH & SESSION
    SWARM --> BUS & LAUNCH & SESSION
    AGENT --> PROVIDER & RT & SESSION
    RT --> BUS & LAUNCH & PLUGINS & TOOLS & HOOKS & MCP & APPROVALS
    PLUGINS --> HOOKS & MCP & UI
    CONFIG & AUTH & BUS --> FSUTIL
```

**Why this target architecture is better (without over-abstracting):**
- Keeps Zig's flat, dependency-free, concrete-struct style — no unnecessary OOP hierarchies or framework layers.
- Eliminates both god modules (`cli.zig`, `hub.zig`) by splitting only along already-existing responsibility seams.
- Restores single ownership for every persistent artifact (`config.json`, `room.jsonl`, `auth.json`, `events.jsonl`) and every cross-process workflow (peer spawning).

---

## 9. Prioritized Remediation Roadmap

### Phase 1 — Immediate Defect & Security Fixes (Low Risk, High Impact)
1. **[ARCH-01]** Unify peer spawning into one command builder; remove `--api-key` from `argv`; fix headless worktree `bus_arg`, `--session`, and `--api-version`.
2. **[ARCH-02]** Replace `session.appendLineToFile` full-file rewrite with `O_APPEND` writes and remove duplicated `agent.appendRoomViaBus`.
3. **[ARCH-07]** Fix `hooks.runShellHook` stderr pipe deadlock by switching to `std.process.run` with timeout.
4. **[ARCH-09]** Extract shared `writeFileAtomic` (`<pid>.<seq>`) and apply it to `auth.zig`, `config.zig:updatePwdApprovals`, and `hub.zig`.
5. **[ARCH-06]** Fix hardcoded `"main"` in `hub.pollEvents` and replace per-file `events/` polling with offset-tailed `events.jsonl`.

### Phase 2 — Core Boundary Cleanup (Medium Effort)
6. **[ARCH-04 & ARCH-08]** Split `AgentHub` into `IpcBus` + `PeerLauncher`; pass dependencies explicitly to `Agent`; remove per-turn `bindToolProviderHandler` mutation and dummy `AgentHub` setup in `main.zig`.
7. **[ARCH-05]** Consolidate `config.json` schema ownership into `config.zig` and remove `writeUnmanagedConfigFields` and direct `config.json` parsing from `plugins.zig`.
8. **[ARCH-10]** Introduce `ProviderClient` (reusable `std.http.Client` + dialect table + mockable seam for `agent.zig` tests).

### Phase 3 — Modularizing `src/cli.zig` & Polish (Larger Effort, Incremental)
9. **[ARCH-03]** Incrementally extract `output.zig` (tool blocks + JSON/NDJSON `ask`), `commands.zig` (slash commands + wizards), and `tty/` (raw-mode input, composer reflow, modal cards) out of `src/cli.zig`.
10. **[ARCH-11 & ARCH-12]** Convert `main.zig` `ParsedArgs` to a per-subcommand tagged union, unify virtual skill URI lookup and directory ignore lists, align version constants with `build.zig.zon`, and reference `markdown_table.zig` in `root.zig` tests.
