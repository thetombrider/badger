# badger
Native Zig coding agent with multi-process sibling peers, hybrid room, MCP, hooks, and plugins

## Install Badger

The installer downloads the latest stable [GitHub release](https://github.com/thetombrider/badger/releases/latest).
It supports macOS and Linux on ARM64 and x86-64. It needs `curl` and either `sha256sum` or `shasum`.
It verifies the binary against the release checksum and installs it in `~/.local/bin` without `sudo`.

```sh
curl -fsSL https://raw.githubusercontent.com/thetombrider/badger/main/install.sh | sh
```

To review the script first, download it to a file:

```sh
curl -fsSLo install.sh https://raw.githubusercontent.com/thetombrider/badger/main/install.sh
```

After you review the script, run `sh install.sh`.
If `~/.local/bin` is not on your `PATH`, add it in your shell config.

```sh
export PATH="$HOME/.local/bin:$PATH"
badger --version
```

To update a release install, run the same installer with `--replace`. This replaces an existing regular file at `~/.local/bin/badger`.

```sh
curl -fsSL https://raw.githubusercontent.com/thetombrider/badger/main/install.sh | sh -s -- --replace
```

## Build and update from source

Build a checkout with Zig 0.17.1. The binary is `zig-out/bin/badger`.

```sh
zig build -Doptimize=ReleaseFast
```

On macOS and Linux, you can opt in to a separate, per-user install. Keep Git
and a compatible Zig compiler on `PATH`. Git needs access to the
[`thetombrider/badger`](https://github.com/thetombrider/badger) repository over HTTPS.
If Git requires authentication, configure a Git credential helper. For GitHub
CLI, run `gh auth login` and then
[`gh auth setup-git`](https://cli.github.com/manual/gh_auth_setup-git).
The updater clears `GIT_*` variables and disables Git terminal prompts.
Environment-only Git credentials, such as `GIT_ASKPASS`, are not supported.

Badger requires the canonical HTTPS URL and does not support SSH rewrites.
If a Git `insteadOf` rule rewrites all GitHub URLs to SSH, add an HTTPS
exception for Badger. Git uses the longest matching prefix, so the broader
rule still applies to other repositories.

```sh
url=https://github.com/thetombrider/badger.git
git config --global --add "url.$url.insteadOf" "$url"
git ls-remote --get-url "$url"
```

The last command must print the canonical HTTPS URL. If a rule already matches
that exact URL, narrow or remove that specific rule.

```sh
./zig-out/bin/badger update --install
"$HOME/.badger/bin/badger" update
```

`--install` creates `~/.badger/bin/badger` only if that path is unused. It does
not change your shell config. To use `badger update` without the full path, put
`~/.badger/bin` ahead of other Badger installs on `PATH`. The updater does not
follow symlinks for `.badger` or `bin`, and neither directory can be writable by
your group or by other users.

The managed install follows `main`, not a stable release channel. Each update
fetches a commit over HTTPS, checks Git object integrity, and builds it locally.
This trusts the repository and its maintainers. It does not verify commit signatures.
Badger skips the build if the commit is already installed. It refuses to update
if `main` no longer contains the installed commit. The updater checks the new
binary before it replaces the old one. A failed update leaves the old binary
in place. Start a new Badger process to use the new binary.

Press Ctrl-C to cancel an update in your terminal. Git and Zig share Badger's
foreground job, so they receive Ctrl-C too.

After an interruption, a later update cleans up a marked staging directory
only if it can lock the directory's lease and confirm that no recorded process
group remains. Other processes in the same group can delay cleanup. If cleanup
stops after it removes the marker, Badger leaves the unmarked directory alone.
Badger also leaves unmarked directories from older versions alone.

`badger update` only updates the managed source install. It does not update a release binary, a normal checkout build, or a package-managed binary.
For a checkout, pull or check out a trusted revision and run `zig build` again.
For a package-managed install, use your package manager. If a managed build
fails after a Zig toolchain change, install the Zig version required by the
new checkout's `build.zig.zon`, then retry.

To run the offline updater integration test on macOS or Linux, run `zig build`
and then `python3 tests/update.py zig-out/bin/badger`. The test uses Git, Python
3, a temporary home, and two local ReleaseFast builds. It does not contact
GitHub or use your installed Badger. Add `--interruptions-only` to test Ctrl-C,
SIGKILL, and staging cleanup without running the ReleaseFast builds.

## Publish a release

Set `.version` in `build.zig.zon` and commit the change. Tag that commit with `v` followed by the same version.
For example, to publish version `0.1.0`:

```sh
git tag v0.1.0
git push origin v0.1.0
```

The release workflow runs the tests and builds the four platform binaries in parallel.
If every job passes, the workflow uploads the binaries and their SHA-256 checksums to a draft release.
After all uploads succeed, the workflow publishes the release and marks it as latest. The installer then downloads that release.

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

## Discover Agent Skills

Badger looks for `<skill>/SKILL.md` in these directories, in this order:

1. `.badger/skills/` in the current workspace
2. `.agents/skills/` in the current workspace
3. `~/.badger/skills/` in your home directory
4. `~/.agents/skills/` in your home directory

If two skills have the same name, Badger uses the first match.

Run `badger skills` to list discovered skills. In an interactive session, use `/skills`.

## Install plugins

```sh
badger plugin add thetombrider/badger-jev-guard   # GitHub: owner/repo[/subdir][#ref]
badger plugin add ./my-plugin                     # local directory, or any git URL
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
