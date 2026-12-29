# Single-agent and swarm smoke matrix

This is the first pass for [#46](https://github.com/thetombrider/badger/issues/46). It covers the product at `5719fc9`, which includes the session-only MCP fix ([#44](https://github.com/thetombrider/badger/issues/44)). MCP OAuth and external-client checks stay in [#45](https://github.com/thetombrider/badger/issues/45) and [#47](https://github.com/thetombrider/badger/issues/47).

**Single-agent** means one Badger conversation with no siblings. It still creates a local bus. **Swarm** means a session with sibling peers. The owner can use a terminal or `ask`. Workers can use a terminal pane or run without a UI. A terminal feature does not apply to a headless worker. A feature that starts a sibling moves the session into swarm mode.

**Pass** and **Fail** report an observed result for the named check. **Untested** means this pass did not verify that product path. The coverage column can list narrower component tests even if the product path is untested. **N/A** means the check does not apply to that mode. Support notes describe the current implementation, not new requirements.

## Repeat the pass

Use Zig 0.17.1, Python 3.11 or later, and Git on macOS or Linux. The TLS probe also needs OpenSSL.

Use a test OS account or VM without saved Badger keys. A temporary `HOME` does not isolate the OS credential store. Some existing cases exercise missing credentials and can reach that store.

Run these commands from the checkout root:

```sh
(
  set -eu
  zig build test --summary all
  zig build --summary all
  env -i PATH="$PATH" python3 -B tests/mcp_session.py zig-out/bin/badger
  for test in idle_composer_resize composer_skill_menu slash_commands shell_hook_interrupt peer_spawn peer_launch_failure; do
    env -i PATH="$PATH" python3 -B "tests/$test.py" zig-out/bin/badger
  done
)
```

The Python session tests create temporary workspaces and homes. They use fake keys and loopback endpoints or stub commands. They do not use real providers, browser OAuth, or a real terminal launcher. The peer tests use real local Git worktrees in their temporary repositories.

Run the shared lifecycle and transport checks separately:

```sh
env -i PATH="$PATH" python3 -B tests/install.py
env -i PATH="$PATH" python3 -B tests/update.py zig-out/bin/badger --interruptions-only
env -i PATH="$PATH" ZIG_GLOBAL_CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/zig" \
  python3 -B tests/provider_tls_rotation.py
```

The installer reads local release fixtures. The updater replaces the network clone with a local repository. The TLS test creates its own certificate authority and endpoint. Run the optional full updater test in the foreground. It performs two ReleaseFast builds and takes longer:

```sh
env -i PATH="$PATH" python3 -B tests/update.py zig-out/bin/badger
```

Check executable discovery without provider config:

```sh
env -i PATH="$PATH" zig-out/bin/badger --help
env -i PATH="$PATH" zig-out/bin/badger --version
```

### Recorded results

Baseline: `5719fc9` plus the test changes in this branch. Host: macOS arm64, Zig 0.17.1, Python 3.12.12. The table records the local run, not results on other platforms.

| Command or script | Result |
| --- | --- |
| `zig build test --summary all` | **Pass**, exit 0. 138/138 tests (131 library, 7 executable). |
| `zig build --summary all` | **Pass**, exit 0. Built `zig-out/bin/badger`. |
| `badger --help` and `badger --version` | **Pass**, exit 0. Help printed CLI usage. Version printed `badger 0.1.0`. |
| `idle_composer_resize.py` | **Pass**, exit 0. Resize in both directions preserved the draft. |
| `composer_skill_menu.py` | **Pass**, exit 0. Skill filter and dismissal preserved the footer position. |
| `slash_commands.py` | **Pass**, exit 0. Session switching, provider and model changes, MCP menu cancellation, and login checks passed. |
| `shell_hook_interrupt.py` | **Pass**, exit 0. Ctrl-C stopped Badger and its startup hook descendants. |
| `mcp_session.py` | **Pass**, exit 0. HTTP tool invocation, session-only isolation, persistent servers, and failed-save fallback. |
| `peer_spawn.py` | **Pass**, exit 0. One single-agent turn and history replay case, plus five swarm cases that share the loopback model fixture. |
| `peer_launch_failure.py` | **Pass**, exit 0. 11/11 cases. |
| `install.py` | **Pass**, exit 0. Install, checksum rejection, replacement, and refusal to replace a symlink. |
| `update.py --interruptions-only` | **Pass**, exit 0. Cancellation and stage cleanup. |
| `update.py` (full) | **Pass**, exit 0 in the foreground. On `4bfcffb`, a background attempt timed out waiting for SIGINT handling. That setup did not establish a product failure. |
| `provider_tls_rotation.py` | **Pass**, exit 0. The transport accepted a renewed certificate and rejected an untrusted issuer. |

The [release workflow](../.github/workflows/release.yml) runs `zig build test`, `zig build`, the installer test, and `mcp_session.py` on Ubuntu for release tags. It does not run the other local scripts in this matrix, including the swarm tests, updater, and TLS probe. The build job also checks `--version` on the Linux x86-64 release binary.

## Conversation and terminal

| Feature | Single-agent support and result | Swarm support and result | Existing coverage or test |
| --- | --- | --- | --- |
| Prompt → streamed reply | Terminal and `ask`. **Pass** for `ask` and a PTY tool turn against local Chat Completions. | Owner and workers. **Pass** for a headless `ask` owner and workers with the same mock. **Untested** in real panes. | `peer_spawn.py`, `mcp_session.py`, `agent.zig`, `provider.zig` |
| Machine output and input | `ask` supports a prompt argument, stdin, plain text, JSON, and NDJSON. **Pass** for prompt argument, `--json`, and `--stream-json`. **Untested** for stdin and plain text. | `ask` supports the same formats. **Pass** for prompt argument and `--json` with a spawned worker. **Untested** for stdin and NDJSON with remote activity. | `peer_spawn.py`, `main.zig`. External clients in #47. |
| Workspace tools | `read_file`, `write_file`, `edit_file`, `list_files`, `grep`, `bash`. **Pass** for `read_file` and provider tool-result replay. **Untested** for the other tools at the CLI level. | Same tools in owner and worker workspaces. **Untested** for a worker file or shell tool call. `spawn_agent` is a separate check below. | `peer_spawn.py`, `agent.zig`, `tools.zig`, `plugins.zig` |
| Composer, resize, keyboard history, prompt queue, turn cancel | Terminal only. **Pass** for idle resize and draft retention. **Untested** for live resize, queue, and model-turn cancel. | Owner and terminal peers only. **Untested** with active peers. | `idle_composer_resize.py`, `tty/composer.zig`, `tty/input.zig`, `provider.zig` |
| `@` file completion, inline file content, pasted images | Terminal only. **Untested** for attachment through the UI to the provider. | Owner and terminal peers only. **Untested**. | `tty/input.zig`, `provider.zig`, `agent.zig` |
| Markdown and tool display, `/detail` or Ctrl+O | Terminal rendering. **Untested** for Markdown formatting and the detail view through a PTY. | Terminal panes can show recent local and remote traces. **Untested** with live workers. | `markdown.zig`, `markdown_table.zig`, `output.zig`, `cli.zig`, `hub_event_log_test.zig` |
| Help, status, usage, exit | `--help`, `--version`, `/help`, `/status`, `/quit` or `/exit`. **Pass** for CLI help and version, `/status` provider and model display, and `/exit`. **Untested** for interactive help content and token accounting. | Owner and terminal peers can show status. **Untested** for the status card with workers. The separate swarm stop checks passed. | `main.zig`, `slash_commands.py`, `peer_launch_failure.py` |
| Save, list, and resume sessions | `sessions`, `--session`, `--resume`, `--continue`, `/new`, `/resume`. **Pass** for listing and replay of a prior tool turn with explicit `ask --resume`. The PTY cases pass for `/new` and `/resume` controls, not replay of prior conversation history. **Fail** for an unknown `ask --resume` ID ([#72](https://github.com/thetombrider/badger/issues/72)). **Untested** for standalone `--continue`. | Owner can switch sessions. **Pass** for `ask --continue` and named `--session` selecting an empty session left by `stop all`, then spawning. No prior turn or peer existed. **Untested** for `/new` or `/resume` while peers are live. A joined pane cannot switch the owner session. | `peer_spawn.py`, `slash_commands.py`, `mcp_session.py`, `session.zig`, `commands.zig` |
| `/clear` and `/compact` | In-memory conversation controls in the interactive command loop. **Untested**. | Same controls in a terminal conversation. **Untested** for per-pane behavior. | Dispatch in `commands.zig`, history in `agent.zig`. No dedicated case found. |

## Providers, configuration, and extensions

| Feature | Single-agent support and result | Swarm support and result | Existing coverage or test |
| --- | --- | --- | --- |
| Provider presets, endpoint, model, API dialect, and hot-swap | OpenRouter, OpenAI, OpenCode Go, Ollama, Azure Foundry, and custom endpoints. **Pass** for local Azure and custom Chat Completions, plus `/provider` and `/model` changes. **Untested** for live presets and CLI Responses. | Owner and worker load provider config. **Pass** for worker model and Azure URL/version propagation. **Untested** for other provider and dialect combinations and live pane changes. | `peer_spawn.py`, `mcp_session.py`, `slash_commands.py`, `config.zig`, `provider.zig`, `peer_launcher.zig` |
| Provider login, logout, and key storage | OpenRouter PKCE, API key, or credential-free Ollama, as supported by the preset. **Pass** for fake-key save failure and Ollama config in the PTY. **Untested** for successful live OAuth, Keychain, and `logout` CLI. | Credentials can pass from owner to worker. **Pass** for fake Azure key delivery without a key in worker argv and for relay timeout cleanup. **Untested** for live auth in separate panes. | `slash_commands.py`, `peer_spawn.py`, `peer_launch_failure.py`, `auth.zig`, `peer_credential.zig` |
| Project and global config, workspace instructions | Config and `AGENTS.md` or `BADGER.md` apply at launch. **Pass** for `/login ollama` writing the fixture home config. **Untested** for merged config and instruction text in actual CLI provider requests. | Each process loads config and instructions from its own working directory and home. **Untested** for shared directory versus worktree precedence. | `config.zig`, `slash_commands.py` |
| Approval modes and workspace rules | Interactive TTY only for native approval cards. **Untested** for a full Accept or Deny turn in this pass. | Native cards apply per interactive pane. **N/A** for headless workers. **Untested** for approvals in a live swarm pane. Cross-pane approval routing is tracked in [#69](https://github.com/thetombrider/badger/issues/69). | `approvals.zig`, `config.zig`, `tty/modals.zig`. External clients in #47. |
| Skills: discovery, listing, and injection | Workspace, home, bundled, and plugin skills. `skills`, `/skills`, `--skill`, and `$` insertion. **Pass** for the `$` menu filter and dismissal. **Untested** for selected skill content in a CLI provider request. | Each process discovers local skills. Terminal panes can use `$`. **Untested** for discovery and injection in a worker. | `composer_skill_menu.py`, `config.zig`, `plugins.zig`, `tty/input.zig` |
| Plugin install, list, and remove | Local directory, local link, Git URL, or GitHub source, with project or global scope. **Untested** at the executable boundary. | Shared workspace install operations, not per-agent actions. **Untested** for visibility in a worktree or a running peer. | `plugin_install.zig` covers local directory, link, local Git ref, and path validation |
| Plugin reload, toggles, RPC tools, commands, UI, and peer profiles | `/plugins` and `/reload` in the command loop. RPC tools also work headless. Plugin UI needs a TTY. **Untested** at the executable boundary. Peer profiles are **N/A** until a peer spawns. | Plugins load per process. Peer profiles can select model and instructions at spawn. **Untested** for worker RPC, profile selection on spawn, and UI. | `plugins.zig` Todo Board RPC integration, typed config and profile tests, `ui.zig` |
| Hooks | Session, turn, and tool hooks. **Pass** for startup shell hook interruption. **Untested** for full hook order and blocking in a CLI turn. | Turn and tool hooks also apply in workers. Agent-driven spawn and message hooks apply to peer tools. **Untested** for worker hook dispatch and blocking. | `shell_hook_interrupt.py`, `hooks.zig`, `plugins.zig` |
| MCP management and scope | Wizard and `/mcp list/add/remove`. **Pass** for cancellation, empty list, and session-only wizard add. The temporary tool disappears on `/new`, `/resume`, and fresh launch. The fixture also covers save failure, collision rejection, a project server loaded from config, and a global server saved by slash command. **Untested** for disconnect and saving a new project server. | Owner and terminal peers can manage their local MCP connections. **Untested** for activation and scope across peers. | `mcp_session.py`, `slash_commands.py`, `config.zig`, `mcp.zig` |
| MCP transports, tools, resources, prompts | Config and plugins can load stdio or HTTP servers. **Pass** for an HTTP tool call and result replay to the local model in a PTY. **Untested** for stdio through the executable, resource and prompt use in a CLI turn, and HTTP authorization challenges ([#45](https://github.com/thetombrider/badger/issues/45)). | Each process owns its MCP connections. **Untested** for worker discovery, invocation, and authorization. | `mcp_session.py`, `mcp.zig` stdio integration for tools, resources, and prompts, `plugins.zig` routing |

## Swarm controls

| Feature | Single-agent result | Swarm support and result | Existing coverage or test |
| --- | --- | --- | --- |
| Spawn, checkout, target room | **N/A**. Spawning a peer enters swarm mode. | `spawn` and `spawn_agent`, shared workspace or Git worktree. **Pass** for both spawn entry points with Git worktrees, default bus, and custom bus in a named session. **Untested** for successful `--shared` with a model turn and real pane launchers. | `peer_spawn.py`, `peer_launch_failure.py`, `peer_launcher.zig` |
| List agents and track status | **N/A** for observing sibling status. | `ls`, `list_agents`, `/agents`. **Pass** for CLI registration, PID, status, and worktree info. **Untested** for `/agents` or model-driven listing of live workers. | `peer_spawn.py`, `peer_launch_failure.py`, `agent.zig` |
| Send or read messages, observe the room | **N/A** for sibling messaging. | `send`, `read`, `@peer`, `@all`, `send_message`, `read_messages`. **Pass** for direct CLI send recorded in the shared room and the worker's first reply. **Untested** for CLI broadcast delivery, `read --as`, `read --follow`, and the terminal peer workflow. | `peer_spawn.py`, `ipc_bus.zig`, `room_append_test.zig`, `cli.zig`, `hub_event_log_test.zig` |
| Wait and stop | **N/A** for waiting on or stopping siblings. | `wait`, `stop`, `stop --clean`, owner shutdown. **Pass** for wait during reservation or after failed launch, cleanup after stop, and spawning into an empty session left by `stop all`. **Untested** for successful `wait --until done` after real model work and interactive owner shutdown with live panes. | `peer_launch_failure.py`, `peer_spawn.py`, `swarm.zig` |
| Restart a completed peer | **N/A**. | `restart_agent` queues work for a live peer in `done` state. **Untested** for a second model turn in the same worker process. | `ipc_bus.zig` covers eligibility and queue routing |

## Checks outside either mode

| Operation | Single-agent / swarm | Result |
| --- | --- | --- |
| Install or replace a release | **N/A** to mode. One binary serves both. | **Pass** against the local release fixture. **Untested** for a live release download. |
| Update a managed source install | **N/A** to mode. | **Pass** for offline install, update, interruption, verification, and stage cleanup. |
| Provider TLS renewal | **N/A** to mode. The probe calls the shared transport directly. | **Pass** for trusted renewal and rejection of an unknown issuer. |

## Known failure: missing or conflicting resume IDs

[Issue #72](https://github.com/thetombrider/badger/issues/72) tracks unknown IDs in `ask` and interactive startup, and conflicting `--session` and `--resume` IDs. This pass reproduces the unknown-ID `ask` case on `5719fc9`. It does not change resume behavior. Expected: an unknown resume ID returns an error before any provider call and leaves no saved session. Interactive `/resume <id>` already rejects an unknown ID in the command dispatcher. `ask --resume <id>` returns success with a fresh conversation instead. It can hide a typo in a client that expects to send the prompt with prior context.

From the checkout root, reuse the smoke test fixture:

```sh
python3 -B - zig-out/bin/badger <<'PY'
from pathlib import Path
import subprocess
import sys

binary = Path(sys.argv[1]).resolve(strict=True)
sys.path.insert(0, "tests")
from peer_spawn import FAKE_KEY, FIXTURE_TEXT, SOLO_PROMPT, PeerSpawnTests

case = PeerSpawnTests()
try:
    case.setUp()
    case.env["AZURE_OPENAI_API_KEY"] = FAKE_KEY
    (case.repo / "fixture.txt").write_text(FIXTURE_TEXT + "\n")
    print("before:", case.run_command(binary, "sessions", "--json").strip())
    result = subprocess.run(
        [binary, "ask", SOLO_PROMPT, "--resume", "missing-id", "--json", *case.provider],
        cwd=case.repo, env=case.env, capture_output=True, text=True, timeout=10,
    )
    print("exit:", result.returncode)
    print("stderr:", result.stderr.strip())
    print("stdout:", result.stdout.strip())
    print("after:", case.run_command(binary, "sessions", "--json").strip())
finally:
    case.doCleanups()
PY
```

Actual result: `before: []`, exit `0`, and empty stderr. The response was `fixture-read-complete` with `session_id: missing-id`. The final session list was `[{"id":"missing-id","messages":4}]`.

## Next coverage

1. Run one canned tool turn in an owner PTY and in a real sibling pane. Exercise Deny, Cancel, and owner shutdown with a live peer.
2. Extend the loopback peer fixture to assert successful `wait --until done`, broadcast delivery, and a second turn through `restart_agent` in the same PID.
3. Run a preconfigured stdio MCP server and an RPC plugin tool through both the standalone CLI and a worker. Check MCP scope with live peers. Keep OAuth coverage in #45.
4. Repeat on Linux. Keep live credentials, browser consent, and external-client acceptance separate from this smoke suite.
