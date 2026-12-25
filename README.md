<p align="center">
  <img src="docs/stemma.png" alt="Stemma logo" width="112" height="112">
</p>

<h1 align="center">Stemma</h1>

<p align="center">
  <strong>A local workbench for tracing and comparing computational experiments</strong>
</p>

<p align="center">
  <a href="CONTRIBUTING.md">Contributing</a> &nbsp;·&nbsp;
  <a href="docs/architecture.md">Architecture</a> &nbsp;·&nbsp;
  <a href="LICENSE">License</a>
</p>

---

## Where did the result change?

You revise a script that cleans a dataset. The final report changes too.
Did the cleaning step produce different data, or did the difference appear
later? If the cleaned data stayed identical, which parts of the analysis
could you reuse?

Stemma is designed to answer those questions by keeping a history of each
experiment. Every run will record the inputs, code, parameters and environment
behind each step, along with the outputs it produced. You’ll be able to trace
a result back to its sources and compare two runs at the point where they
first diverged.

## How an experiment will work

- **Run a workflow.** Describe the steps and connect each named output to the
  inputs that depend on it. Stemma will run the steps locally in dependency
  order and preserve the history of each run.
- **Verify a baseline.** Choose a previous run and repeat the work without
  cached results. Stemma will compare each output with its baseline before
  starting dependent steps. At the first difference, it will preserve both
  outputs and identify the step and output that changed.
- **Explore a variation.** Fork the experiment to try new inputs, parameters
  or code. Each branch will have its own history and baseline, with a record
  of where it began.

A matching checksum establishes that two outputs contain the same bytes.
Judging whether a result is scientifically sound remains part of the analysis.

## Project guide

| Topic | What you’ll find |
| --- | --- |
| [Contributing](CONTRIBUTING.md) | Development requirements, environment setup, issue reports and pull requests |
| [Architecture](docs/architecture.md) | How workflows, execution, storage, provenance and verification fit together |
| [Artifact Catalog](docs/artifact-catalog.md) | How Stemma identifies stored outputs and checks their integrity |
| [License](LICENSE) | Free Use, No Resale License (FUNR) v1.0 |
