# Contributing to viinovi

Start with the [architecture guide](Docs/architecture.md) to see how a
change fits into an experiment. For a new feature, describe the problem it
solves for someone running, comparing or reproducing an experiment.

## Development requirements

Use Git and [mise](https://mise.jdx.dev/) on a machine with a native build
toolchain and SQLite development headers. On Ubuntu, the headers come with
the libsqlite3-dev package. The project pins its Swift and
Rust toolchains, Pkl, SwiftLint, actionlint, hk and Cocogitto in
[mise.toml](mise.toml). The Swift package targets macOS 15 or later, and
[continuous integration](.github/workflows/ci.yml) runs on Ubuntu 24.04.

The structural fingerprint library is a Git submodule. Make sure your Git
credentials give you access to both repositories before setting up the
workspace.

## Set up the environment

1. Clone the repository with its submodules. For an existing checkout,
   initialize and update the submodules recursively. Use the revision
   recorded by viinovi so that local builds and CI use the same library.
2. Review and trust the project’s mise configuration, then install the
   pinned tools. Use the project environment for builds and checks.
3. Run the setup task defined in [mise.toml](mise.toml) to validate and
   install the Git hooks. Repeat this for each new clone.
4. Run the build and test tasks to verify the setup. The build compiles
   the Rust library before linking `viinovi-server`. SwiftPM uses the
   dependency versions recorded in [Package.resolved](Package.resolved).

Run `mise run build` for both debug executables or `mise run release` for
optimized builds. To build just the HTTP client without Rust, run
`swift build --force-resolved-versions --product viinovi-cli`.

Start the server with `mise run serve`. In another terminal, run
`swift run --force-resolved-versions viinovi-cli` to check `GET /health`.
The client prints `ok` on success. It connects to `127.0.0.1` on port
8080 by default. Set `VIINOVI_PORT` to match the server if it uses another port.

## Open an issue

Search [existing issues](https://github.com/john-eevee/viinovi/issues) first.
If a report already covers the problem, add your observations there.

For a [new issue](https://github.com/john-eevee/viinovi/issues/new), give
the report a title that names the affected behavior. Include the smallest
workflow or input that reproduces the problem, what you expected, what
happened and the revision and environment you used. For a verification
failure, identify the baseline, the first affected step and the output
that differed. Remove credentials and private data from attachments.

For a design proposal, describe the intended user outcome and any tradeoffs
for reproducibility, storage or compatibility. Discuss changes to artifact
identity, provenance or verification rules before implementing them.

## Open a pull request

1. Create a branch from the current default branch. Keep the change focused
   on one issue or design decision.
2. Update the relevant tests and documentation. For a change to experiment
   behavior, cover both the expected outcome and the failure that should
   stop dependent work.
3. Run the project’s check task. It checks formatting, lint, configuration,
   tests and coverage. viinovi requires zero lint violations and at least
   80% line coverage across Core, Adapters and Server. CI also validates
   commit history and builds both release executables.
4. Use [Conventional Commits](https://www.conventionalcommits.org/) for
   commit messages. If you change Swift dependencies, refresh and include
   the lockfile. If you change the fingerprint library, include the new
   submodule revision and link its corresponding change.
5. [Open a pull request](https://github.com/john-eevee/viinovi/pulls) with
   the reason for the change, the related issue, the checks you ran and
   any remaining limitations. Call out changes that affect saved runs,
   database compatibility or the interpretation of earlier results.
