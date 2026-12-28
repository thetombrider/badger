# Badger benchmarks

These measurements cover interactive startup and headless requests. They do not measure model latency, coding quality, or memory use over a long session.

## Interactive startup

Measured on an Apple M1 Mac with 8 GiB RAM and macOS 27.3, using a native Zig 0.17.1 `ReleaseFast` build. The binary was 2.54 MiB. Across 30 clean-profile launches after three warmups, the prompt accepted input in 28 ms median and 43 ms at p95. Median peak memory use was 5.5 MiB.

## Headless requests

`badger ask --stream-json` ran against a local test server that returned responses without delay. Each build and workload ran 50 times after five warmups. Both builds used the same build mode, and runs alternated between builds. Cells show median and p95 in milliseconds.

| Workload | Launch to exit, before → after | `done` to exit, before → after |
| --- | ---: | ---: |
| Response only | 95.89 / 101.03 → 13.18 / 21.19 | 84.46 / 87.60 → 1.39 / 2.56 |
| One `read_file` call | 95.00 / 104.29 → 12.67 / 15.18 | 82.84 / 87.10 → 1.99 / 2.53 |

The peer event watcher used to sleep for 80 ms between polls. It now waits on an event with the same timeout, so shutdown can wake it immediately. This does not remove the separate grace period for requests that spawn peers.

## Run the headless benchmark

Run the benchmark from the repository root with Python 3. You do not need an API key or a model download.

```sh
zig build -Doptimize=ReleaseFast
python3 benchmarks/ask.py zig-out/bin/badger
```

Pass two binary paths to compare builds in the same run.
