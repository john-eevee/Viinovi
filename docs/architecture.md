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

When cleaning finishes, the executor will send the output to storage. Once
storage returns a pinned location, the executor will register the artifact
with the catalog. The run history will connect that artifact to
the cleaning step, its input dataset, the script revision, the parameters
and the execution environment. The statistics step will then receive the
registered output through its named input.

Two runs can produce identical bytes from different scripts. Storage can
share the bytes while the run history preserves both explanations. This
distinction matters when a researcher asks why a result appeared or whether
a previous computation can be reused.

## Checking a stored artifact

The catalog will resolve the exact object revision and compare the storage
provider’s checksum when a comparable value is available. A mismatch stops
the check before download. Otherwise, the catalog checks the downloaded
bytes against the registered digest and size.

For an artifact with a saved structural fingerprint, a worker can compare
the checked file with that reference using the same format and schema.
A structural comparison can recognize equivalent content in files with
different byte sequences. The [Artifact Catalog guide](artifact-catalog.md)
explains the evidence behind each integrity decision.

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
