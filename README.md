# Badger

Badger is a terminal coding agent written in Zig. Use it for an interactive coding session, a one-off request from a script, or work split across peer agents.

## Install Badger

Install the latest stable release on macOS or Linux (ARM64 or x86-64). You do not need Git, Zig, or a GitHub account.

```sh
curl -fsSL https://raw.githubusercontent.com/thetombrider/badger/main/install.sh | sh
```

The [installer](install.sh) uses `sha256sum` or `shasum` to verify the binary. It installs `badger` in `~/.local/bin` without `sudo`. You can also download a binary and its checksum from [GitHub Releases](https://github.com/thetombrider/badger/releases/latest).

If `badger` is not on your `PATH`, add `~/.local/bin` in your shell config. To add it for the current shell and check the installed version, run:

```sh
export PATH="$HOME/.local/bin:$PATH"
badger --version
```

## Start a session

Open a project directory you trust. Sign in to OpenRouter, the default model provider, then start Badger:

```sh
badger login
badger
```

Type `/help` to see the commands or `/resume` to reopen a saved session. For a single request without an interactive session, run:

```sh
badger ask "Summarize the structure of this repository."
```

For other providers, see `badger --help` or use `/login` in an interactive session.

## What you can do

- **Work with peers**: Run peer agents as separate processes. `badger spawn` creates an isolated Git worktree by default.
- **Script one-off requests**: Use `badger ask --stream-json` for newline-delimited JSON with response text and tool events.
- **Add tools and instructions**: Connect Model Context Protocol (MCP) servers and extend Badger with Agent Skills, hooks, and plugins.

See the [usage guide](docs/usage.md) for setup and examples.

## Update Badger

If you installed a release, rerun the installer with `--replace`:

```sh
curl -fsSL https://raw.githubusercontent.com/thetombrider/badger/main/install.sh \
  | sh -s -- --replace
```

This replaces `~/.local/bin/badger`. The `badger update` command is for [managed source installs](docs/development.md#track-main-with-a-managed-source-install), not release binaries.

## Build from source

Clone the public repository and build with Zig 0.17.1:

```sh
git clone https://github.com/thetombrider/badger.git
cd badger
zig build -Doptimize=ReleaseFast
./zig-out/bin/badger --version
```

See the [development guide](docs/development.md) for tests and release publishing, or the [benchmarks](benchmarks/README.md) for startup and headless timings.
