# Publish a new workflow schema version

Prepare the release in the `viinovi/viinovi` checkout. The schema lives in
`Config/workflow/Workflow.pkl`. The public [viinovi/workflow releases](https://github.com/viinovi/workflow/releases)
host the package files that Pkl downloads.

This guide uses `0.1.1` as an example. Choose an unused version for your
release. The matching tag is `workflow-v0.1.1`. Run the commands in Bash
from the viinovi repository root with the [project toolchain](https://github.com/viinovi/viinovi/blob/main/CONTRIBUTING.md)
and Pkl 0.33.0.

## 1. Update the schema and package version

1. Edit `Config/workflow/Workflow.pkl` and update the examples and tests
   affected by your change. Keep the workflow format at
   `workflow.schemaVersion = 1` for compatible releases. Swift currently
   accepts only format 1.
2. Set `version = "0.1.1"` in `Config/workflow/PklProject`. The project
   derives the metadata and ZIP URLs from that value.
3. Check the [release list](https://github.com/viinovi/workflow/releases)
   for the version you chose. The publisher also checks for existing tags
   and drafts before uploading.

## 2. Generate the new pinned reference

Build a preview with Pkl before running the Swift release script. The script
checks that the new reference already appears in the workflow guide.

```bash
(
  set -e
  version=$(pkl eval -x package.version Config/workflow/PklProject)
  mkdir -p .build
  preview=$(mktemp -d .build/workflow-preview.XXXXXX)
  pkl project package --skip-publish-check --output-path "$preview" Config/workflow
  uri=$(pkl eval -x package.uri Config/workflow/PklProject)
  hash=$(cat "$preview/workflow@$version.sha256")
  printf 'amends "%s::sha256:%s#/Workflow.pkl"\n' "$uri" "$hash"
)
```

The last line is the exact `amends` statement for the new release. Its hash
comes from the metadata sidecar. The metadata contains the ZIP checksum.
Regenerate the line after any change to the package contents or version.

## 3. Update the loader, guide and tests

- In `Sources/ViinoviWorkflow/WorkflowDefinition+Load.swift`, replace
  `packageURI` with the printed URI up to `::sha256:`. Update the hash in
  `schemaURI` and keep `#/Workflow.pkl` at the end. The loader accepts one
  exact package reference. Workflows using an earlier pin need the new line
  when they upgrade viinovi.
- In [Use a released schema](workflows.md#use-a-released-schema), paste the
  entire `amends` line into the example. Update the release link, package
  version and format description.
- In `Tests/ViinoviServerTests/WorkflowTests.swift`, check
  `rejectUnapprovedModules`. Its version substitution must change the
  approved URI. For `0.1.1`, use
  `uri.replacingOccurrences(of: "0.1.1", with: "0.1.0")`.

## 4. Build and verify the release files

Run these commands in the same shell. Keep `tag` and `assets` for local
publication and verification. Each build needs a fresh output directory.

```bash
version=$(pkl eval -x package.version Config/workflow/PklProject)
tag="workflow-v$version"
assets=".build/$tag-$(date +%s)"
mise run fingerprint &&
  swift test --force-resolved-versions --filter Workflow &&
  swift build --force-resolved-versions --product viinovi-cli &&
  swift Scripts/workflow-package.swift "$tag" "$assets"
```

The script checks the tag, metadata, both SHA-256 sidecars and the ZIP
contents. It installs the package in a temporary cache, compares the local
and packaged examples, and validates the packaged graph with `viinovi-cli`.
Check that the printed reference matches the guide. Commit the reviewed
source, tests and documentation together.

## 5. Publish once

Choose either a local release or GitHub Actions. Both use the same Swift
script. It creates a draft in `viinovi/workflow`, uploads the four files,
then downloads each one and compares its bytes with the local copy. It
checks the pinned `amends` line in the release notes before publishing.

### Publish from your checkout

Install the GitHub CLI and use a fine-grained token with **Contents read
and write** access to `viinovi/workflow`. Paste the token at the hidden
prompt. The subshell keeps it out of the parent shell.

```bash
(
  read -rs -p 'GitHub token for viinovi/workflow: ' GH_TOKEN
  echo
  export GH_TOKEN
  swift Scripts/workflow-package.swift "$tag" "$assets" --publish
)
```

### Publish with GitHub Actions

In `viinovi/viinovi`, configure the `workflow-release` environment with
the `WORKFLOW_RELEASE_TOKEN` secret using the permissions above. Set the
repository variable `WORKFLOW_RELEASE_REPOSITORY` to `viinovi/workflow`.
Without that variable, the workflow builds the package and skips publication.

From the reviewed release commit in `viinovi/viinovi`, push the matching tag.
The [release workflow](https://github.com/viinovi/viinovi/blob/main/.github/workflows/workflow-release.yml)
builds the assets, publishes them and runs the anonymous checks.

```bash
git tag -a "$tag" -m "Release workflow schema $version" &&
  git push origin "refs/tags/$tag"
```

## 6. Verify the public package

After a local release, run the check below with the same build files.
The Actions `anonymous` job runs it automatically. Pkl and the viinovi CLI
each start with an empty cache and repeat the check with a warm cache.
Success prints the pinned reference and exits with status 0.

```bash
swift Scripts/workflow-package.swift "$tag" "$assets" --published
```

If the public check fails, inspect the release and retry only `--published`.
If verification stopped at a draft, inspect that draft before retrying.
The publisher rejects existing drafts, tags and releases. Use a new version
for changes to published files.
