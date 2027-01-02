# viinovi architecture

viinovi will connect every output to the step that produced it and the steps
that consumed it. When you rerun an experiment, those connections will help
you trace a changed result back to the first output that differed.

See the [server API](server-api.md) for authenticated workflow submission, execution and history.

## Swift package targets

- `ViinoviCore` defines workflows, artifact models, services and the protocols
  they use for storage, persistence, fingerprinting and step execution.
- `ViinoviWorkflow` loads and validates local and pinned Pkl workflows for
  the CLI and adapters.
- `ViinoviAdapters` depends on Core and Workflow. It runs microVMs,
  connects to SQLite and S3, and links the Rust fingerprint engine.
- `ViinoviServer` depends on all three targets. It reads server settings, connects
  the services to their adapters and serves the HTTP routes as `viinovi-server`.
- `ViinoviCLI` builds as `viinovi-cli` without the Rust engine. It checks
  server health through HTTP and validates workflows locally.

## How the parts work together

| Part | Responsibility | What it passes on |
| --- | --- | --- |
| Workflow | Define steps, named inputs and outputs, and their dependencies | A plan the executor can follow |
| Orchestrator | Validate a workflow, assign uploads and release handoffs | A run with named inputs, outputs and fingerprint references |
| Step executor | Run a step with checked inputs and transfer its outputs | File sizes, SHA-256 digests and uploaded bytes |
| Object storage | Keep immutable copies of input and output bytes | A pinned location for each stored object |
| Artifact Catalog | Register objects, resolve their locations and track integrity | Artifact identities and verification evidence |
| Run history | Connect each step’s inputs and outputs to its code, parameters and environment | A record of how a result was produced |
| Workflow verifier | Compare each output with the corresponding baseline output | A decision to continue or stop, with evidence of any difference |

## Defining a workflow

For a walkthrough with a runnable example, see the [workflow guide](workflows.md).

Start with the [sequence summary example](https://github.com/john-eevee/Viinovi/blob/main/Examples/workflow.pkl). It
amends the [Pkl workflow schema](https://github.com/viinovi/viinovi/blob/main/Config/workflow/Workflow.pkl) and gives the
workflow a stable ID, name and optional description. Version 1 describes
an acyclic graph. Each key in `steps` is a unique step name. Edges use
that name to identify the node. Each named port carries one or more files.

Declare at least one environment in `microVMs`. Each entry takes exactly one
path, either `image` for an existing VM image or `build` for an external
build file. Every step must select a declared environment by setting `microVM`
to its name. In the example, `clean` and `stats` share the `analysis` image
and `report` uses the `reporting` build file. The loader checks the
declarations and references and preserves the paths as written for the
step executor.

An edge connects a `from` endpoint to a `to` endpoint. Each endpoint has
a node and a port. The reserved node `workflow` supplies external inputs
and receives final outputs. Every step input and workflow output needs
exactly one source. A source can supply several destinations.

Formats must match across the edge. A destination that requires a
fingerprint must receive the same algorithm and profile version from its
source. Every step output gets a fingerprint. When the port omits a profile,
viinovi uses `structural` version 1 for that format. The catalog defines
which combinations are supported. The sequence summary requests an
order-independent FASTA fingerprint and uses the default for its CSV table
and JSON summary.

### Step entrypoints

Each step declares one `entrypoint`. Steps that share an image can run
different programs. The program runs inside the guest and can read
`/viinovi/in` and write to `/viinovi/out`.

- **Command** passes the executable and arguments literally. For example,
  `entrypoint { command = List("/bin/cp", "/viinovi/in/data", "/viinovi/out/result") }`
  copies one file. Use a script for shell expansion, pipes and redirects.
- **Inline script** accepts a one-liner or a multiline Pkl string. The
  example uses a one-liner for `stats` and a block for `report`.
- **Script file** uses `entrypoint { file = "clean.sh" }`. The orchestrator
  reads the file once when it loads the workflow. Paths are relative to
  the workflow file. Use a regular UTF-8 file up to 1 MiB without symlinks
  or parent directory traversal.

Scripts run with `/bin/sh -e` by default. Set `interpreter` to a guest
executable for another language, such as `/usr/bin/python3`. The guest
receives the script path as an argument. A nonzero exit status stops the
step before output collection.

Inspect the evaluated definition from the repository root.

```sh
pkl eval -f json Examples/workflow.pkl
```

## Running a workflow

Create one `WorkflowOrchestrator` per workflow. Its initializer loads and
validates the Pkl module. Supply a `WorkflowStepExecutor` and implementations
of `WorkflowUploads` and `WorkflowArtifacts`. viinovi's `ArtifactUploads`
and `ArtifactCatalog` implement the latter two protocols. The catalog
requires a running fingerprint dispatcher.

Each call to `run(inputs:)` takes registered artifact IDs grouped by port
and filename. It returns an in-memory `WorkflowRun` with its own run ID.

1. The orchestrator stages checked copies of each input before invoking
   the executor. The executor receives the step name, VM declaration,
   resolved program, checked inputs with their artifact handles and output selectors.
2. The executor reports the SHA-256 and size of each output. The orchestrator
   requests an upload grant and assigns the transfer to the executor on a
   storage miss. It checks the completed registration against the reported
   bytes. A reused blob still gets its own artifact ID.
3. The orchestrator waits for a committed fingerprint reference bound to
   those bytes. Only after every output passes does it assign handoffs to
   the destinations. An upload or fingerprint failure stops the run.
4. A handoff identifies both endpoints and carries the artifact handle and
   fingerprint reference for every filename. Both `stats.data` and
   `report.data` receive the same `clean.data` evidence. Before each consumer
   starts, the catalog checks every pinned file's SHA-256 and size again.

Two runs can produce identical bytes from different scripts. Storage can
share the bytes while the run history preserves both explanations. This
distinction matters when a researcher asks why a result appeared or whether
a previous computation can be reused.

## Multi-file inputs and outputs

In the [sequence summary workflow](https://github.com/john-eevee/Viinovi/blob/main/Examples/workflow.pkl), the
`workflow.raw` port accepts FASTA filenames matching `*.fa`. Given an
orchestrator and two registered artifact IDs, bind both files to that port.

```swift
let run = try await orchestrator.run(inputs: [
  "raw": ["a.fa": firstID, "b.fa": secondID]
])
```

Use basenames as keys. The workflow input glob checks every supplied name.
An empty binding or a name that fails the pattern stops the run.

The `clean` step reads both files and writes its results under
`/viinovi/out/reads/`. Its output glob collects every matching file.
If `clean` produces `a.fa` and `b.fa`, the two consumers receive the
same artifacts at different guest paths.

| Port | Pkl glob | Guest paths |
| --- | --- | --- |
| `clean.raw` | `raw/*.fa` | `/viinovi/in/raw/a.fa`, `/viinovi/in/raw/b.fa` |
| `clean.data` | `reads/*.fa` | `/viinovi/out/reads/a.fa`, `/viinovi/out/reads/b.fa` |
| `stats.data` | `samples/*.fa` | `/viinovi/in/samples/a.fa`, `/viinovi/in/samples/b.fa` |
| `report.data` | Omitted | `/viinovi/in/data/a.fa`, `/viinovi/in/data/b.fa` |

Each file has its own artifact ID, SHA-256, size and fingerprint reference.
To trace `b.fa`, compare the producer's output with the consumer's handoff.

```swift
let produced = run.steps["clean"]?.outputs["data"]?["b.fa"]
let received = run.steps["stats"]?.inputs["data"]?.files["b.fa"]
```

The orchestrator releases both handoffs only after every output has been
registered and fingerprinted. If fingerprinting `b.fa` fails, neither
consumer starts, even if `a.fa` succeeded.

### Glob rules

- Use relative paths with literal directories. In the final filename,
  `*` matches zero or more characters and `?` matches one. Matching is
  case-sensitive. Absolute paths, `.`, `..`, empty components and `**`
  are invalid.
- An input glob sets the guest directory and requires every incoming
  basename to match. Without one, a single file appears at
  `/viinovi/in/<port>` and multiple files at `/viinovi/in/<port>/<filename>`.
  Conflicting input paths stop the step before launch.
- An output glob selects one or more regular files. Without one, the
  executor looks for the literal port name in `/viinovi/out`. The host
  rejects empty matches, links and overlapping selections before upload.
  Unrelated files stay private to the workspace.

## MicroVM file exchange

Pass a `VirtioFSExecutor` to the orchestrator to run steps on Linux x86-64.
Give it an existing private workspace directory, a `VMImageResolver`, a
`QEMUVirtioFSLauncher` and the same `ArtifactUploads` instance used by the
orchestrator. The resolver maps each image or external build declaration to a
prepared raw disk or a kernel and initramfs. QEMU uses a temporary writable
overlay for raw disks. The launcher requires KVM, QEMU and a `virtiofsd`
that supports `--readonly` and namespace isolation.

Each step gets fresh shares. The executor copies each input into
`/viinovi/in` and checks its SHA-256 and size against the handoff.
The host daemon exports that share read-only. The guest writes results
under `/viinovi/out`. Install the [guest agent](https://github.com/john-eevee/Viinovi/blob/main/Scripts/viinovi-guest.sh)
in the image and run it as root after mounting devtmpfs. It reads the step
name from the virtio-serial port, exports it as `VIINOVI_STEP` and mounts
both shares. The agent reads the program arguments from the reserved
`/viinovi/in/.viinovi/` directory and returns the exit status over the
serial port. Run the agent with BusyBox ash or Bash for `read -d` support.
The guest must power off after the agent exits.

The host collects outputs after the VM and both daemons stop. The executor
keeps the selected bytes through publication and releases the workspace
on success, reuse, failure or cancellation.

### Real guest smoke test

From the repository root, run the guest smoke tests. The runner checks
host prerequisites, prepares the BusyBox initramfs and builds the Rust
fingerprint library. It uses the running kernel by default. The kernel
needs devtmpfs, virtio PCI, virtio console, FUSE and virtiofs built in.

```sh
./Scripts/run-virtiofs-smoke.sh
```

Set `VIINOVI_VM_KERNEL`, `VIINOVI_VIRTIOFSD` or `BUSYBOX` to supply custom
paths. For a dependency check alone, run `sh Scripts/check-virtiofs-deps.sh`
with `VIINOVI_VM_KERNEL` set.

The workflow test uses three KVM guests and a test object store. It checks
that the script file, one-liner and block produce a fingerprinted JSON
summary. The command test checks literal arguments, read-only inputs and
propagation of a nonzero exit status.

### Short-read alignment smoke test

The [alignment workflow](https://github.com/john-eevee/Viinovi/blob/main/Tests/Fixtures/alignment.pkl) runs Minimap2
in a KVM guest with a synthetic 8,192-base FASTA reference and four
150-base FASTQ reads. The [test](https://github.com/viinovi/viinovi/blob/main/Tests/ViinoviServerTests/AlignmentSmokeTests.swift)
checks the SAM records for forward and reverse alignments at positions
501 and 2001, one mismatch at an alignment starting at 5001, and one
unmapped read. It checks the saved SAM fingerprint and passes the same
artifact to a second guest, which reports three mapped reads and one
unmapped read in a CSV. The object store runs in memory for this test.

Use the same kernel, BusyBox and virtiofsd prerequisites as above. From
the repository root, download and verify the
[Minimap2 2.31 Linux release](https://github.com/lh3/minimap2/releases/tag/v2.31)
and build the alignment guest. The preparation script includes the
executable and its shared libraries in `.build/virtiofs-alignment.cpio.gz`.

```sh
mkdir -p .build
curl -fsSL -o .build/minimap2.tar.bz2 \
  https://github.com/lh3/minimap2/releases/download/v2.31/minimap2-2.31_x64-linux.tar.bz2
echo '300bc287f05eb890c6211fa7db043ce98320a401621fadd1cfdbeabd1a6e4ab5  .build/minimap2.tar.bz2' | sha256sum -c -
tar -xjf .build/minimap2.tar.bz2 -C .build minimap2-2.31_x64-linux/minimap2
BUSYBOX=/usr/bin/busybox MINIMAP2=.build/minimap2-2.31_x64-linux/minimap2 \
  sh Scripts/prepare-virtiofs-smoke.sh
VIINOVI_ALIGNMENT_SMOKE=1 \
  VIINOVI_VM_KERNEL=/path/to/vmlinuz \
  VIINOVI_VIRTIOFSD=/usr/lib/virtiofsd \
  swift test --force-resolved-versions --filter minimap2AlignmentSmoke
```

## Storing and checking an artifact

The [Artifact Catalog guide](artifact-catalog.md) describes the storage and
verification services that a workflow can use.

1. [Register an artifact](artifact-catalog.md#start-an-upload). viinovi
   checks for a verified blob with the same SHA-256 in the configured
   bucket. Each import gets its own ID. On a miss, the client sends bytes
   directly to S3 and viinovi verifies the size and SHA-256 before
   registering the pinned version. Files larger than 5 GiB can resume
   from the parts S3 has already received.
2. [Generate a reference](artifact-catalog.md#generating-and-verifying-fingerprints).
   The catalog checks the artifact before the worker computes its structural
   fingerprint. The worker saves the reference in S3 and the catalog records
   its version and comparison profile.
3. [Verify the artifact](artifact-catalog.md#verification-sequence).
   The worker checks both pinned objects and recomputes the fingerprint with
   the saved profile. A compatible mismatch invalidates the registration.
   [Cancelling the job](artifact-catalog.md#cancelling-a-job) preserves prior
   integrity and prevents a late result from changing it.

## Verifying a run

A baseline is a run chosen for comparison. During verification, the executor
will rerun each step without using cached outputs. The verifier will compare
each new output’s exact digest with the digest recorded for the same step
and named output in the baseline.

If the cleaned dataset differs, viinovi will stop before calculating statistics
or producing a report. It will retain the baseline and new artifacts, the
step and output names, and both digests. The researcher can inspect the
first difference without losing either result.

A changed output means the runs diverged. The original artifact may still
pass every integrity check. Only evidence about that stored artifact can
justify invalidating it.

## Reusing work and exploring alternatives

For ordinary runs, the planned cache will need to account for the step’s
code, inputs, parameters and environment. Equal outputs alone cannot show
that two computations were interchangeable. A cache hit will still need a
history record linking the new run to the result it reused.

A fork will record the run it started from and keep its own history and
baseline. A researcher can try a different cleaning policy on the fork
while continuing to verify the original experiment against its own baseline.
