<p align="center">
  <img src="Docs/viinovi.svg" alt="viinovi logo" width="112" height="112">
</p>

<h1 align="center">viinovi</h1>

<p align="center">Pronounced <em>vee-no-vee</em></p>

<p align="center">
  <strong>A local workbench for tracing and comparing computational experiments</strong>
</p>

<p align="center">
  <a href="CONTRIBUTING.md">Contributing</a> &nbsp;·&nbsp;
  <a href="Docs/workflows.md">Workflows</a> &nbsp;·&nbsp;
  <a href="Docs/architecture.md">Architecture</a> &nbsp;·&nbsp;
  <a href="LICENSE">License</a>
</p>

---

## What makes a result reproducible?

You change a data cleaning rule and rerun an analysis. The estimated effect
is smaller. Did the new rule change the result, or did the analysis draw a
different random sample?

An isolated computing environment can keep software versions and dependencies
fixed. Two runs inside it can still draw different samples, and parallel
calculations can round differently when they add values in a different order.
To isolate the effect of the cleaning rule, you can hold the random seed
fixed, record which observations were sampled and repeat the comparison
across several seeds. That shows how much the estimate varies by chance.

**What counts as the same result depends on the research question.** A byte
checksum can detect a change in a file, even when the only difference is
whitespace. A structural fingerprint can recognize the same JSON data after
its object keys have been reordered. For a numerical estimate, researchers
may instead agree in advance on a tolerance that reflects the precision
their question requires.

viinovi will record the inputs, code, parameters and environment behind each
step, along with the outputs it produced. You’ll be able to trace a difference
back to the first step where it appeared and inspect what changed there.

## How an experiment will work

- **Run a workflow.** Describe the steps and connect each named output to the
  inputs that depend on it. viinovi will run the steps locally in dependency
  order and preserve the history of each run.
- **Verify a baseline.** Choose a previous run and repeat the work without
  cached results. viinovi’s first verification mode will require an exact byte
  match before starting dependent steps. At the first difference, it will
  preserve both outputs and identify the step and output that changed.
- **Explore a variation.** Fork the experiment to try new inputs, parameters
  or code. Each branch will have its own history and baseline, with a record
  of where it began.

## Project guide

| Topic | What you’ll find |
| --- | --- |
| [Contributing](CONTRIBUTING.md) | Development requirements, environment setup, issue reports and pull requests |
| [Architecture](Docs/architecture.md) | How workflows, execution, storage, provenance and verification fit together |
| [Workflows](Docs/workflows.md) | Write a Pkl workflow, run the example in microVMs and trace files between steps |
| [Server API](Docs/server-api.md) | Submit workflows, run job graphs, inspect results and manage assets |
| [Artifact Catalog](Docs/artifact-catalog.md) | How viinovi identifies stored outputs and checks their integrity |
| [License](LICENSE) | Free Use, No Resale License (FUNR) v1.0 |
