# Stemma architecture

Stemma will connect every output to the step that produced it and the steps
that consumed it. When you rerun an experiment, those connections will help
you trace a changed result back to the first output that differed.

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

Start with the [sequence summary example](../examples/workflow.pkl). It
amends the [Pkl workflow schema](../config/Workflow.pkl) and gives the
workflow a stable ID, name and optional description. Version 1 describes
an acyclic graph. Each key in `steps` is a unique step name. Edges use
that name to identify the node. Each named port carries one required file.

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
Stemma uses `structural` version 1 for that format. The catalog defines
which combinations are supported. The sequence summary requests an
order-independent FASTA fingerprint and uses the default for its CSV table
and JSON summary.

Inspect the evaluated definition from the repository root.

```sh
pkl eval -f json examples/workflow.pkl
```

## Running a workflow

Create one `WorkflowOrchestrator` per workflow. Its initializer loads and
validates the Pkl module. Supply a `WorkflowStepExecutor` and implementations
of `WorkflowUploads` and `WorkflowArtifacts`. Stemma's `ArtifactUploads`
and `ArtifactCatalog` implement the latter two protocols. The catalog
requires a running fingerprint dispatcher.

Call `run(inputs:)` with a registered artifact ID for each workflow input.
Each invocation has its own run ID and returns an in-memory `WorkflowRun`.
The Pkl file declares the policy. The run records the evidence.

1. The orchestrator stages checked copies of each input before invoking
   the executor. The executor receives the step name, VM declaration and
   local file paths.
2. The executor reports the SHA-256 and size of each output. The orchestrator
   requests an upload grant and assigns the transfer to the executor on a
   storage miss. It checks the completed registration against the reported
   bytes. A reused blob still gets its own artifact ID.
3. The orchestrator waits for a committed fingerprint reference bound to
   those bytes. Only after every output passes does it assign handoffs to
   the destinations. An upload or fingerprint failure stops the run.
4. A handoff identifies both endpoints and carries the artifact handle and
   fingerprint reference. Both `stats.data` and `report.data` receive the
   same `clean.data` evidence. Before each consumer starts, the catalog
   checks the pinned file's SHA-256 and size again during staging.

Two runs can produce identical bytes from different scripts. Storage can
share the bytes while the run history preserves both explanations. This
distinction matters when a researcher asks why a result appeared or whether
a previous computation can be reused.

## Storing and checking an artifact

The [Artifact Catalog guide](artifact-catalog.md) describes the storage and
verification services that a workflow can use.

1. [Register an artifact](artifact-catalog.md#start-an-upload). Stemma
   checks for a verified blob with the same SHA-256 in the configured
   bucket. Each import gets its own ID. On a miss, the client sends bytes
   directly to S3 and Stemma verifies the size and SHA-256 before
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

If the cleaned dataset differs, Stemma will stop before calculating statistics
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
