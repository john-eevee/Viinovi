# Stemma

Stemma is a workbench for running computational experiments locally and
comparing the results of successive runs.

Suppose you change a script that cleans a dataset. The final report changes,
too. Which step first produced different bytes? Which later steps used that
output? If the cleaned data stayed identical, could you reuse it and still
keep a record of the new script?

The plan is to record each run as it happens. Each step has named inputs and
outputs. A run records the code, parameters, environment and input artifacts
that produced each output. That history lets two runs share an artifact while
keeping separate records of how they produced it.

## First milestone

The local executor will run steps in dependency order. Verification will
rerun every step without using cached results and compare each output with
the baseline before starting dependent work. At the first mismatch, Stemma
will stop the run and keep the output, the step and port names, and both
checksums. A fork will have its own history and baseline.

Matching checksums establish byte identity. Whether the result is
scientifically sound is a separate question.

## Running the server

This repository contains the Swift server. It currently serves `GET /health`.
Experiment execution and the concrete storage/worker integrations are still in
design. The local artifact catalog implements registration, integrity checks
and durable fingerprint verification intents behind injected boundaries.
See [Artifact Catalog](docs/artifact-catalog.md) for its domain model,
operation contracts, Mermaid diagrams, recovery behavior and remaining
integration work.

Install [mise](https://mise.jdx.dev/) and run these commands from the repository root.

```sh
git submodule update --init --recursive
mise trust
mise install
mise run setup
mise run serve
```

The server listens on `127.0.0.1:8080`. In another terminal, check that it
returns `ok`.

```sh
curl -fsS http://127.0.0.1:8080/health
```

Press Ctrl+C to shut down.

## Structural fingerprints

The Swift `Stemma` module uses the vendored [Rust library](vendored/structural-fingerprint)
to fingerprint artifacts. The build, serve, test and coverage tasks compile
the locked Rust static library before SwiftPM links it. For direct SwiftPM
commands, run `mise run fingerprint` first, or `mise run fingerprint-release`
for a release build.

```swift
import Foundation
import Stemma

let json = Fingerprinter(format: .json)
let digest = try json.digest(.bytes(Data("{\"a\":1}".utf8)))
let manifest = try json.manifest(.path("result.json"))
```

The digest is 32 bytes and the manifest is JSON. Both methods run synchronously.
Use a `Fingerprinter.CancellationToken` to cancel work from another thread.
For CRAM, pass the reference sequence as `referenceFASTA`. The library
[documents supported formats and modes](vendored/structural-fingerprint/README.md).

GitHub Actions checks out the submodule. If it requires separate access,
set `STEMMA_SUBMODULE_TOKEN` to a token with read access to both repositories.

## Configuration

`mise run serve` reads [config/server.pkl](config/server.pkl) at startup.
It amends [ServerConfig.pkl](config/ServerConfig.pkl), which restricts the
port to an integer from 1 to 65535. Edit the file or point `STEMMA_CONFIG`
at another local module. Relative paths start at the working directory.

```sh
mise run config-check
STEMMA_CONFIG=config/server.pkl STEMMA_PORT=9000 mise run serve
```

`STEMMA_PORT` overrides the file's port. A missing or invalid configured
module stops startup even when the port is overridden. If you launch the
binary directly without `STEMMA_CONFIG`, the default port is 8080.

PklSwift launches the `pkl` executable from `PATH` or `PKL_EXEC` when a
module is configured. Mise installs it for local development. Evaluation
allows local and built-in modules, blocks external resource reads and
times out after five seconds.

## Development

Run `mise run setup` once per clone to install the Git hooks. Before each
commit, hk checks formatting, lint and the Pkl configuration. Cocogitto
checks the message against Conventional Commits. Use `mise run commits`
to check the full history.

Hummingbird handles HTTP and graceful shutdown. PklSwift loads the file, and
Swift Configuration reads the environment. SwiftLog records requests.
Hummingbird's metrics middleware uses Swift Metrics. A metrics backend is
needed to export those measurements.

| Command | Purpose |
| --- | --- |
| `mise run build` | Build the server |
| `mise run test` | Run the Swift Testing suite |
| `mise run fmt` | Format Swift files with the toolchain's formatter |
| `mise run config-check` | Evaluate the selected Pkl module and print its JSON |
| `mise run lint` | Run SwiftLint and actionlint |
| `mise run coverage` | Measure line coverage and write `.build/reports/coverage.json` |
| `mise run score` | Report coverage and the share of Swift files with zero lint violations |
| `mise run check` | Check formatting, lint, tests and coverage |
| `mise run ci` | Run the checks and build the release binary |

The checks require zero lint violations and at least 80% line coverage in
`Sources/Stemma`. The executable entry point, tests and dependencies are
outside the coverage calculation.

`mise.toml` pins the development tools. SwiftPM resolves library versions
from `Package.swift` and locks them in `Package.resolved`. After editing the
manifest, run `mise run resolve` and commit the updated lockfile.
