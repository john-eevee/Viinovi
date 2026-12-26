# Stemma architecture

Stemma will connect every output to the step that produced it and the steps
that consumed it. When you rerun an experiment, those connections will help
you trace a changed result back to the first output that differed.

## How the parts work together

| Part | Responsibility | What it passes on |
| --- | --- | --- |
| Workflow | Define steps, named inputs and outputs, and their dependencies | A plan the executor can follow |
| Local executor | Run ready steps and coordinate checks before releasing outputs | Produced files and the circumstances of each step |
| Object storage | Keep immutable copies of input and output bytes | A pinned location for each stored object |
| Artifact Catalog | Register objects, resolve their locations and track integrity | Artifact identities and verification evidence |
| Run history | Connect each step’s inputs and outputs to its code, parameters and environment | A record of how a result was produced |
| Workflow verifier | Compare each output with the corresponding baseline output | A decision to continue or stop, with evidence of any difference |

## From a workflow to a result

Imagine an experiment that cleans a dataset, calculates statistics and
produces a report. The statistics step takes the cleaned dataset as input.
The report depends on the statistics. Those connections tell the executor
which steps must finish before the next one can start.

When cleaning finishes, the executor will submit the output's SHA-256 and
size to the catalog. The catalog will register a verified match immediately
or request a direct upload. The run history will connect that artifact to
the cleaning step, its input dataset, the script revision, the parameters
and the execution environment. The statistics step will then receive the
registered output through its named input.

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
