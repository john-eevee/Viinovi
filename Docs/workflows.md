# Writing and running viinovi workflows

A workflow describes which programs to run, where they read and write files,
and how those files move between steps. You can run the same Pkl definition
with different inputs. viinovi records the actual files and fingerprints in
the run result.

See the [server API](server-api.md) to submit a bundle, run a graph or one
target job, and inspect the results after a restart.

## Try the sequence summary

The [example workflow](https://github.com/john-eevee/Viinovi/blob/main/Examples/workflow.pkl) counts FASTA records across
two files. The `clean` step copies both files, `stats` counts the records,
and `report` checks the count against the files before writing a JSON summary.

With [Pkl installed](https://pkl-lang.org/main/current/pkl-cli/index.html#installation), inspect the definition from the
repository root.

```sh
pkl eval -f json Examples/workflow.pkl
```

Look for `steps` and `edges` in the JSON. Pkl expands the shared port
definitions and fills in defaults. viinovi checks the connections, file
patterns and fingerprint profiles when it loads the workflow.

### Run the example in real microVMs

The Swift smoke test runs the example with a test artifact store and three
KVM guests. It supplies `a.fa` and `b.fa`, each with one record. You can
use it without configuring a storage server.

Use a Linux x86-64 host with access to `/dev/kvm`, QEMU at
`/usr/bin/qemu-system-x86_64`, and `virtiofsd` with read-only share and
namespace isolation support. You also need static BusyBox, `cpio`, `gzip`,
the [development tools](https://github.com/john-eevee/Viinovi/blob/main/CONTRIBUTING.md) and a guest kernel with devtmpfs,
virtio PCI, virtio console, FUSE and virtiofs built in.

From the repository root, run the guest smoke tests. The runner checks
dependencies, builds the initramfs and fingerprint library, and runs both
the workflow and guest command tests.

```sh
./Scripts/run-virtiofs-smoke.sh
```

The runner looks for the running kernel under `/usr/lib/modules` and
`/boot`. Set `VIINOVI_VM_KERNEL` to a compatible kernel image if your
kernel needs modules for virtiofs. Set `BUSYBOX` and `VIINOVI_VIRTIOFSD`
to override the detected executables.

Check that `virtioFSSmoke` **passed**. The test checks that both consumers
received the same two artifacts and that the fingerprinted file
`summary-42.json` contains `{"count":2}`. The test keeps the result in
memory. For a second example using Minimap2, see the
[short-read alignment test](architecture.md#short-read-alignment-smoke-test).

## Write your own workflow

### Use a released schema

Save this example as `count.pkl` in any directory. It uses the public
[workflow 0.1.0 package](https://github.com/viinovi/workflow/releases/tag/workflow-v0.1.0)
to describe a step that counts records across one or more FASTA files and
writes a single CSV file. You only need [Pkl](https://pkl-lang.org/main/current/pkl-cli/index.html#installation)
to inspect the definition.

```pkl
amends "package://github.com/viinovi/workflow/releases/download/workflow-v0.1.0/workflow@0.1.0::sha256:397377a2faec9d24979d742f3501361d3c57e3d213ecb29eeebe85b8053b016b#/Workflow.pkl"

workflow {
  id = "count-fasta"
  name = "Count FASTA records"
  description = "Count records across all input FASTA files."
  author = "The Viinovi Authors"
  license = "FUNR v1.0"
  url = "https://github.com/viinovi/viinovi/blob/main/Docs/workflows.md"
  version = "1.0.0"
}

microVMs {
  ["tools"] { image = "images/tools.img" }
}

inputs { ["raw"] { format = "fasta"; glob = "*.fa" } }
outputs { ["counts"] { format = "csv" } }

steps {
  ["count"] {
    microVM = "tools"
    inputs { ["reads"] { format = "fasta"; glob = "reads/*.fa" } }
    outputs { ["table"] { format = "csv" } }
    entrypoint {
      script = """
        awk 'BEGIN {print "count"} /^>/ {n++} END {print n+0}' \
          /viinovi/in/reads/*.fa > /viinovi/out/table
        """
    }
  }
}

edges {
  new {
    from { node = "workflow"; port = "raw" }
    to { node = "count"; port = "reads" }
  }
  new {
    from { node = "count"; port = "table" }
    to { node = "workflow"; port = "counts" }
  }
}
```

From the directory containing `count.pkl`, inspect the expanded workflow.

```sh
pkl eval -f json count.pkl
```

Look for `workflow.schemaVersion` set to 1 and two edges connecting
`workflow.raw` to `count.reads` and `count.table` to `workflow.counts`.
If you have the viinovi CLI installed, check the graph as well.

```sh
viinovi-cli validate count.pkl
```

The CLI prints `ok` on success. Both commands work without the guest
image. To run the step, provide `images/tools.img` with `awk` installed.

On first use, Pkl downloads the package anonymously and caches it. The
SHA-256 in `amends` pins the metadata, which contains the ZIP checksum.
Keep the entire line, including `#/Workflow.pkl`, when copying it from the
release notes. viinovi accepts this exact package reference, local modules
and the Pkl standard library. Set `VIINOVI_WORKFLOW_CACHE` to choose a
separate cache for CLI validation.

For local development, replace the first line with
`amends "Config/workflow/Workflow.pkl"` when `count.pkl` is at the
repository root. For other locations, use a path relative to `count.pkl`.
See the [release procedure](workflow-releases.md) for publishing details.

### Describe the workflow

The `workflow` block requires a nonempty `id` and `name`. Keep the ID stable
across runs. The `schemaVersion` field identifies the workflow format. It
defaults to 1, the format supported by viinovi and package 0.1.0.

You can use `description` to summarize the workflow, `author` to credit its
creator, `license` to name its license and `url` to link to its source.
The `version` field identifies the workflow release. All five fields are
optional strings and default to `null`.

### Connect steps

Each key in `steps` is a unique name. Use it as the `node` in an edge.
The reserved name `workflow` identifies the external inputs and outputs.
In the example, `workflow.raw` supplies `count.reads` and `count.table`
becomes the final result at `workflow.counts`.

Give each step input and workflow output exactly one source. A source can
feed several destinations, as `clean.data` does in the sequence summary.
viinovi uses the edges to determine execution order. Each step waits for
all its inputs. A cycle prevents the workflow from loading.

### Choose a guest and program

Declare at least one entry in `microVMs`. Give each entry either an
`image` path or a `build` path to an external build file. The runner's
image resolver maps the declaration to a prepared disk or kernel and
initramfs. Replace `images/tools.img` with a declaration your resolver
recognizes. The smoke test resolves both example declarations to the
same BusyBox guest.

Each step selects a guest by name and gets a fresh VM. Include the tools
your program needs and the [viinovi guest agent](https://github.com/john-eevee/Viinovi/blob/main/Scripts/viinovi-guest.sh)
in the image. The agent exports the step name as `VIINOVI_STEP` and mounts
`/viinovi/in` read-only and `/viinovi/out` writable. See
[guest setup](architecture.md#microvm-file-exchange) for boot requirements.

Choose one entrypoint per step.

| Form | Example | How it runs |
| --- | --- | --- |
| Command | `entrypoint { command = List("/bin/cp", "/viinovi/in/data", "/viinovi/out/result") }` | Passes literal arguments to the guest executable. |
| Script | `entrypoint { script = "cat /viinovi/in/reads/*.fa > /viinovi/out/result" }` | Runs a one-liner or a multiline block with shell expansion and redirects. |
| File | `entrypoint { file = "clean.sh" }` | Reads the script relative to the workflow file when the orchestrator loads it. |

Scripts use `/bin/sh -e` by default. A nonzero exit status stops the step
before viinovi collects its outputs. For another language, set
`interpreter = "/usr/bin/python3"` alongside `script` or `file` and
install that executable in the guest. Use regular UTF-8 script files up
to 1 MiB with no symlinks or parent traversal. Reload the workflow after
editing a script file.

## Map files to ports

Use a single filename for each port name and each supplied file key.
An input glob checks **every** supplied basename. An output glob collects
**all** matching files. The port carries the whole set across each edge.

| Declaration | With a glob | Without a glob |
| --- | --- | --- |
| Workflow input or output | Every basename must match the filename pattern. | Accepts one or more files. |
| Step input | `reads/*.fa` stages `a.fa` at `/viinovi/in/reads/a.fa`. | One file becomes `/viinovi/in/<port>`. Several become `/viinovi/in/<port>/<filename>`. |
| Step output | `results/*.json` collects every matching file under `/viinovi/out/results/`. | Write one file at `/viinovi/out/<port>`. |

Use an explicit input glob when your script needs the same directory for
one file and many. For example, to run the sequence summary with a single
FASTA file, change the `report` step's `data` input to
`["data"] = (sequences) { glob = "data/*.fa" }`. This keeps the file
where the report script looks for it.

Patterns are case-sensitive. Use relative paths with literal directories.
Only the final filename can contain `*` for zero or more characters or
`?` for one character. Avoid absolute paths, empty components, `.`, `..`
and `**`. Reserve `/viinovi/in/.viinovi/` for the guest agent.

Create output subdirectories in your program. viinovi collects files after
the guest exits successfully. Each output must match at least one regular
file. Links and overlapping output selections fail the step. Unmatched
files stay in the temporary workspace.

## Bind inputs and inspect results

To run your own workflow, call `WorkflowOrchestrator` from Swift inside
the package. The [smoke test](https://github.com/viinovi/viinovi/blob/main/Tests/ViinoviServerTests/WorkflowOrchestratorTests.swift)
shows how to load a Pkl file and supply test inputs. See
[runner setup](architecture.md#running-a-workflow) for the executor,
upload and catalog services.

Given an orchestrator loaded with `count.pkl` and two registered artifact
IDs, bind both files to `raw`. The glob checks the names you supply here.

```swift
let run = try await orchestrator.run(inputs: [
  "raw": ["a.fa": firstID, "b.fa": secondID]
])
let result = run.outputs["counts"]?.files["table"]
```

The result key is `table` because the guest wrote `/viinovi/out/table`.
For two files with one record each, the CSV contains a `count` header
followed by `2` on the next line.
The edge changes the port name to `counts` and preserves the filename.
Use `result?.handle.id` to identify the artifact in the
[catalog](artifact-catalog.md).

### Follow a handoff

viinovi registers and fingerprints each output file before releasing any
of the step's handoffs. A handoff carries the producer and consumer
endpoints and the evidence for each file. viinovi checks the SHA-256 and size
again before staging the file for the consumer.

For a run of `Examples/workflow.pkl`, compare the two records for `b.fa`.

```swift
let produced = run.steps["clean"]?.outputs["data"]?["b.fa"]
let received = run.steps["stats"]?.inputs["data"]?.files["b.fa"]
```

Both records should carry the same artifact handle and fingerprint
reference. A failed upload or fingerprint stops the run before either
consumer starts.

### Choose a fingerprint

Use the same `format` at both ends of an edge. Every step output defaults
to the `structural` fingerprint algorithm, version 1. If a destination
requires a particular algorithm and version, declare that profile at
the source too. The sequence summary uses this reusable FASTA port.

```pkl
local sequences = new Port {
  format = "fasta"
  fingerprint = new Fingerprint { algorithm = "order-independent" }
}
```

This profile compares FASTA records independently of their order.
The SHA-256 still identifies the exact bytes of each file. See the
[fingerprint specification](https://github.com/john-eevee/Viinovi/blob/main/Vendored/structural-fingerprint/docs/fingerprint-specification.md)
for format-specific behavior.
