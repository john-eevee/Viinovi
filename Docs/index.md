---
description: A local workbench for tracing and comparing computational experiments.
---
# viinovi

**viinovi** (pronounced *vee-no-vee*) is a local workbench for tracing and
comparing computational experiments. It connects every output to the step that
produced it and the steps that consumed it, so a changed result can be traced
back to the first output that differed.

## Guides

- [Architecture](architecture.md) — how workflows, execution, storage,
  provenance and verification fit together.
- [Workflows](workflows.md) — write a Pkl workflow, run the example in
  microVMs and trace files between steps.
- [Artifact Catalog](artifact-catalog.md) — how viinovi identifies stored
  outputs and checks their integrity.

## Project

- [Contributing](https://github.com/john-eevee/Viinovi/blob/main/CONTRIBUTING.md)
- [Source on GitHub](https://github.com/john-eevee/Viinovi)
