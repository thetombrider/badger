# Develop and release Badger

Use Zig 0.17.1 to build and test Badger. See the [README](../README.md#build-from-source) for the build command.

## Run the tests

Run the Zig tests, installer test, and MCP session test from the repository root:

```sh
zig build test
python3 tests/install.py
zig build
python3 tests/mcp_session.py zig-out/bin/badger
```

On macOS or Linux, use the offline updater test to exercise managed source installs. It uses Git, a temporary home, and two local ReleaseFast builds. It does not contact GitHub or use your installed Badger.

```sh
zig build
python3 tests/update.py zig-out/bin/badger
```

Add `--interruptions-only` to test cancellation and staging cleanup without running the ReleaseFast builds.

### Test HTTP MCP connections

Run the HTTP MCP and OAuth tests from the repository root on macOS or Linux. The tests use loopback servers, temporary config, and fake credentials. The OAuth test uses a simulated browser.

```sh
zig build
python3 -B tests/mcp_http.py zig-out/bin/badger
python3 -B tests/mcp_oauth.py zig-out/bin/badger
```

The release workflow also runs these tests.

## Track `main` with a managed source install

Use this option to build from `main` instead of installing a stable release binary. It needs Git and the Zig version in `build.zig.zon` on your `PATH`. The public repository does not require GitHub credentials.

From a checkout, build Badger and run `update --install`. Use the installed binary for later updates:

```sh
zig build -Doptimize=ReleaseFast
./zig-out/bin/badger update --install
"$HOME/.badger/bin/badger" update
```

`--install` creates `~/.badger/bin/badger` only if that path is unused. Badger rejects symlinks for `.badger` or `bin`, and those directories must not allow writes from other users or groups. To use the managed binary by default, put `~/.badger/bin` before other Badger installs on `PATH`.

Each update fetches `main` over HTTPS, checks Git object integrity, and builds locally. It does not verify commit signatures. Badger skips the build if the installed commit is current. It refuses to update if `main` no longer contains that commit.

Badger checks the new binary before it replaces the old one. A failed update leaves the old binary in place. Start a new Badger process to use the new binary.

Press Ctrl-C to cancel a foreground update. After an interruption, a later update removes a marked staging directory only if it can lock the lease and no recorded process group remains. It leaves unmarked staging directories alone.

### Fix Git URL rewrites

The updater requires the canonical HTTPS URL. If an `insteadOf` rule rewrites GitHub URLs to SSH, add an HTTPS exception for Badger:

```sh
url=https://github.com/thetombrider/badger.git
git config --global --add "url.$url.insteadOf" "$url"
git ls-remote --get-url "$url"
```

The last command must print the canonical HTTPS URL. If a rule already matches that exact URL, narrow or remove that rule. The updater clears `GIT_*` variables and disables Git terminal prompts, so `GIT_ASKPASS` does not apply.

## Publish a release

Set `.version` in `build.zig.zon` and push that commit to `main`. Tag the version commit with `v` followed by the same version. For example, to publish version `0.1.1` from that commit:

```sh
git tag -a v0.1.1 -m "Badger v0.1.1"
git push origin v0.1.1
```

The [release workflow](../.github/workflows/release.yml) runs the tests and builds four platform binaries in parallel. After all jobs pass, it verifies the checksums and uploads the assets to a draft release. It publishes the release only after all uploads succeed, then marks it as latest for the installer.
