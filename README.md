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
Experiment execution, storage and verification are still in design.

Install [mise](https://mise.jdx.dev/) and run these commands from the repository root.

```sh
mise trust
mise install
mise run serve
```

The server listens on `127.0.0.1:8080`. In another terminal, check that it
returns `ok`.

```sh
curl -fsS http://127.0.0.1:8080/health
```

Set `STEMMA_PORT` to choose another port. Press Ctrl+C to shut down.

## Development

Hummingbird handles HTTP and graceful shutdown. Swift Configuration reads
the port, SwiftLog records requests, and Hummingbird's metrics middleware
uses Swift Metrics. A metrics backend is needed to export those measurements.

| Command | Purpose |
| --- | --- |
| `mise run build` | Build the server |
| `mise run test` | Run the Swift Testing suite |
| `mise run fmt` | Format Swift files with the toolchain's formatter |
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
