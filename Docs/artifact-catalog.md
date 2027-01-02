# Artifact Catalog

viinovi · Module 01 · Artifact foundation

## Purpose

The catalog is the authority over registered artifact identity, its immutable
storage location, reference fingerprint and integrity evidence. It is not an
object store, a fingerprint engine, a workflow scheduler or a scientific
compatibility validator. It coordinates those responsibilities through narrow
boundaries.

The central invariant is:

**A checksum mismatch stops the operation before any structural fingerprint is
computed. A confirmed fingerprint mismatch invalidates the artifact without
overwriting the original fingerprint file.**

The `viinovi-structural-v2` prefix changes FASTA and FASTQ fingerprints
without changing the artifacts' SHA-256 checksums. Regenerate references
created with the previous prefix before verification to avoid invalidating
an artifact whose bytes still match.

The immutable, Sendable catalog coordinates three injected dependencies.
SQLite stores each registration, its reference, integrity evidence and
verification requests. The dispatcher submits committed requests to workers.
The storage connector supplies pinned metadata and streams bytes to disk.

## Vocabulary and identity

| Term | Meaning |
| --- | --- |
| Artifact ID | Logical identity of a registration, a UUID. Independent of filename, storage address and other registrations. |
| Artifact blob | Immutable byte identity: content digest (algorithm and raw digest bytes), size, pinned location. Equal bytes can be shared by the storage layer. |
| Artifact location | Storage namespace, object key and explicit immutable revision. A connector must honor the revision; an unversioned mutable key is not acceptable. |
| Artifact record | Persistent registration, reference, integrity state and observation history. |
| Artifact handle | Resolved ID and blob address; a handle is not an authorization to trust the bytes. |
| Artifact digest | Exact byte checksum, represented by a canonical algorithm identifier and raw digest bytes. No implicit ETag, string or encoding equality. |
| Storage checksum | Optional comparable whole-object checksum obtained from the provider. Record the expected value at import if available. |
| Fingerprint reference | Immutable fingerprint-file blob, target artifact digest, and profile (format, algorithm and schema version). |
| Staged artifact | Temporary, checked local file obtained by fetching a pinned object. Its caller owns cleanup. |
| Fingerprint job | Durable request to generate a reference or verify against one. Each job identifies the pinned artifact and the chosen profile or reference. |
| Artifact integrity | Unverified, verified by a recorded job, or invalidated with evidence. |

Byte identity and structural identity must remain distinct. Two differently
ordered FASTA files can be distinct blobs even if a format-aware fingerprint
considers them equivalent. Never use a structural match to identify the exact
bytes for cache reuse, storage deduplication, a workflow port digest or a
FailFast baseline.

An original filename is descriptive metadata. Provenance and scientific
contracts (reference genome, coordinate system, producing step, port, run,
etc.) belong to subsequent modules; equal bytes do not imply equal provenance
or compatible scientific meaning.

## Module boundary

```mermaid
flowchart TD
  C[Import or inspection] --> A[ArtifactCatalog]
  A --> R[ArtifactRepository]
  A --> S[ArtifactStorage]
  A --> D[FingerprintDispatcher]
  R --> Q[(SQLite)]
  S --> O[(Immutable object storage)]
  D --> W[Fingerprint workers]
  W --> E[Structural fingerprint engine]
  W -. worker entry point .-> A
```

| Component | Responsibility |
| --- | --- |
| Catalog | Resolve pinned inputs, apply checksum and transfer checks, request generation or verification, interpret comparison results |
| Repository | Store records and evidence, enforce one-time reference binding, serialize claims and commit verdicts |
| Storage | Read metadata, stream the specified revision and compute actual-byte receipts |
| Dispatcher | Submit envelopes, handle duplicate delivery and replay committed requests |
| Worker | Generate or compare structural roots using the supplied profile |

### Sources

- `Artifact.swift` defines identity, references, integrity and observations.
- `ArtifactCatalog.swift` coordinates storage, dispatch and verification.
- `ArtifactStorage.swift` defines the storage and staging contracts.
- `FingerprintJob.swift` defines the dispatcher, worker and job envelope.
- `StructuralFingerprintWorker.swift` runs the Rust engine and handles the
  reference format. `LocalFingerprintDispatcher.swift` runs committed jobs.
- `FingerprintRoutes.swift` provides the HTTP endpoints.
- `ArtifactRepository.swift` defines persistence and claim operations.
- `SQLiteArtifactRepository.swift` and `SQLiteVerification.swift` implement
  the repository using GRDB.swift. `ArtifactSchema.swift` defines the
  versioned schema and migration.
- `Tests/ViinoviServerTests/Artifacts/` exercises SQLite with test storage,
  dispatch and worker implementations.

The catalog and its protocols live in `ViinoviCore`. The SQLite, S3 and
fingerprint implementations live in `ViinoviAdapters`. The server uses
package access to connect them and expose the catalog over HTTP.

## Operation contract

| Operation | Result and effects |
| --- | --- |
| `register(registration)` | Registers an already-published immutable blob, allocates a logical ID and records expected checksum/reference if provided. Starts unverified. No remote write. |
| `inspect(id)` | Returns the record including invalidation evidence. Works even after invalidation. |
| `resolve(id)` | Returns the pinned handle; rejects unknown/invalidated IDs. No network or proof of trust. |
| `checksum(id)` | Reads pinned metadata only. Returns matched, unavailable or mismatched. A confirmed mismatch records evidence and invalidates registrations sharing the pinned version. No fingerprint job is started. |
| `fetch(id)` | Runs the checksum gate, downloads to private staging, checks actual exact byte digest and size, and optionally verifies the expected provider checksum. Returns a staged file or throws. Does not itself establish structural verification. |
| `attachFingerprint(reference, to: id)` | Explicit one-time initial reference attachment. Does not mark verified. Rejects incompatible target digest, invalidated artifact and any overwrite. |
| `generateFingerprint(id, profile:)` | Request one immutable reference for a registered artifact. Generation leaves integrity unverified. |
| `fingerprint(id)` | Require a reference, check metadata, persist the evidence and request together, then submit the newly created envelope. Concurrent requests share the active job ID. |
| `verify(id)` | Same operation as `fingerprint(id)`. Returns a job ID. |
| `cancelFingerprintJob(id)` | Cancel a queued or running job and revoke any active claim. |
| `runFingerprintJob(job, using: worker)` | Worker entry point. Claim the exact envelope, check the artifact and generate a reference or compare it with the checked reference. |
| `repository.lookup(digest:)` | Return all matching logical IDs, including quarantined aliases. |
| `repository.job(id)` / `repository.jobs(for: id)` | Inspect one attempt or the history of a registration in submission order. |
| `invalidate(id, reason:)` | Quarantines the affected registrations, preserves the first invalidation reason and revokes active jobs. Does not delete bytes or references. Idempotent. |

The application provides a writable database path, storage and a dispatcher.
The parent directory must exist. The [contribution guide](https://github.com/john-eevee/Viinovi/blob/main/CONTRIBUTING.md)
covers build requirements.

A verification request returns a job ID. The worker adapter receives the
submitted envelope and passes it to the catalog for execution. Consumers
requiring fresh verification should check that this particular job matched.
Inspection provides the registration’s current integrity and evidence.
Run CPU-intensive comparisons on a bounded execution resource.

## Direct S3 uploads

Clients send file bytes directly to object storage using signed URLs.
viinovi coordinates the upload and verifies the stored object before
registration. The upload endpoints are available only when the Pkl module
defines `storage`.

### Configuration

Set `storage` in [server.pkl](https://github.com/john-eevee/Viinovi/blob/main/Config/server.pkl) to an instance of
`S3Storage` from [ServerConfig.pkl](https://github.com/john-eevee/Viinovi/blob/main/Config/ServerConfig.pkl). The endpoint
must be reachable from both the client and the server. Use HTTPS outside
local development.

| Setting | Purpose |
| --- | --- |
| `endpoint` | Required S3 service origin, including scheme and optional port, without a bucket or path |
| `bucket` | Required existing bucket with versioning enabled |
| `region` | Signing region, defaulting to `us-east-1` |
| `pathStyle` | Put the bucket in the path by default. Set to false for bucket-prefixed hostnames |
| `uploadTTLSeconds` | PUT URL lifetime, from 1 to 604800 seconds. The default is 900 |
| `catalogPath` | Persistent SQLite file, defaulting to `catalog.sqlite` in the working directory |

Supply `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` in the server environment.
Temporary credentials also require `AWS_SESSION_TOKEN` and may expire sooner
than the signed URL. The server needs permission to put objects and read
current and versioned objects under the bucket's `artifacts/` and
`fingerprints/` prefixes. Multipart uploads also require permission to
list parts and abort uploads. Grant `s3:DeleteObjectVersion` on
`artifacts/` for redundant uploads and on `fingerprints/` for cancelled
generation jobs.
The provider must support Signature V4, conditional writes and versioned
reads. Single PUTs require whole-object SHA-256 metadata. Browser uploads
need bucket CORS rules allowing PUT and the returned headers from the
client's origin.

Storage-backed requests require a bearer access token. See the
[server API](server-api.md#deployment) for provider setup and owner assignment.

### Start an upload

Send a JSON request to `POST /artifacts/uploads` with `sha256` (base64 of
the 32 digest bytes for the entire file), `byteCount` and an optional
`originalName`. Each import gets a new registration with its own filename,
fingerprint reference and history.

viinovi looks up the exact SHA-256 in the configured storage namespace.
For a verified match, it checks the pinned S3 version, byte count and any
available whole-object SHA-256. A multipart version has already passed a
full streaming check. Its composite checksum cannot establish byte identity.

- **Reuse.** The response contains `artifactID` and `reused` set to true.
  Registration is complete. Use the artifact ID directly for fingerprint
  jobs. There is no PUT URL or further upload step.
- **New upload.** If the index has no match or the pinned version is
  missing or damaged, viinovi reserves a unique key and returns an
  `uploadID`. Keep this ID to resume after a restart. SQLite stores the
  expected identity and bucket. Signed URLs and credentials stay out of
  the catalog.

A conflicting size for the same digest returns HTTP 409. Storage failures
such as an unavailable provider or an unexpected revision return HTTP 502.
The service assumes a trusted local client with access to the configured
bucket. A client that knows a digest and size can request reuse.

**Up to 5 GiB**, the response includes a single `url`, `headers` and
`expiresInSeconds`. Send the raw file with a PUT and every returned header.
The signature binds the checksum and requires a new object. viinovi checks
the full SHA-256, size and version ID from one HEAD response at completion.

### Resume a multipart upload

**Above 5 GiB**, viinovi starts an S3 multipart upload and stores its provider
ID in SQLite. The response includes `partSize`, `partCount`, `uploadedParts`
and `assembled`. Parts start at 64 MiB and grow in whole MiB increments to
stay within 10,000 parts. The last part can be shorter. viinovi accepts up to
10,000 parts of 5 GiB each, subject to the provider's object size limit.

1. Request a signed URL for each missing part with
   `POST /artifacts/uploads/{uploadID}/parts/{number}`. Part numbers begin at
   one. The response includes the URL, its lifetime, the zero-based byte
   `offset` and exact `byteCount`. PUT that range of the file to the URL.
2. After an interruption, call `GET /artifacts/uploads/{uploadID}`. viinovi
   lists the parts recorded by S3 across all pages. `uploadedParts` includes
   only parts of the expected size. Request fresh URLs for the remaining
   numbers. Uploading a part again replaces that part.
3. If `assembled` is true, skip the PUTs and retry completion. If the
   response already contains `artifactID`, registration has succeeded.
   To abandon an unfinished multipart upload, stop sending parts and call
   `DELETE /artifacts/uploads/{uploadID}` before assembly.

The URL lifetime applies to each PUT. Keep signed URLs private. For more
details, see the [S3 part limits](https://docs.aws.amazon.com/AmazonS3/latest/userguide/qfacts.html)
and [ListParts](https://docs.aws.amazon.com/AmazonS3/latest/API/API_ListParts.html).

### Complete and verify

Call `POST /artifacts/uploads/{uploadID}/complete` with an empty body.
For multipart uploads, viinovi checks that every part has the expected size
and sends the ordered part numbers and ETags to S3. It saves the assembled
version ID before streaming that exact revision through SHA-256. The server
counts the bytes as it reads them, without staging a second file. S3's
composite checksum and ETags cannot establish the original file's SHA-256.
See [S3 checksum types](https://docs.aws.amazon.com/AmazonS3/latest/userguide/checking-object-integrity-upload.html).

Completion waits for verification and can take time for large files.
An interrupted verification can be retried against the saved revision.
If S3 assembled the object but the completion response was lost, viinovi
can recover the version with HEAD and verify the bytes before registration.

Only a matching digest and byte count allow registration. Completion returns
`artifactID` and repeating it returns the same ID. A missing part or mismatch
returns HTTP 409. Missing version IDs, malformed metadata and provider
failures return HTTP 502. A digest mismatch on an assembled object requires
a new upload. The storage adapter pins all later reads to the registered
version and computes SHA-256 from the downloaded bytes.

### Concurrent imports and cleanup

Two clients can start uploads before either finishes. After verifying the
bytes, viinovi uses a single SQLite transaction to select the canonical
version, register the import and mark the upload complete. The unique
key combines the storage namespace, digest algorithm and raw digest.
Both registrations resolve to the same pinned version.

When a second upload loses the race, that transaction records its exact
version for cleanup. The server checks for registrations using the version
before deleting it. Cleanup runs at startup and every minute, independently
of the upload response. Failed deletions remain pending for retry. A
version already removed by an earlier attempt counts as a successful cleanup.

## The cheap checksum gate

There are three related but separate identities:

1. **Exact content digest:** mandatory, computed over stored bytes at import.
   Used as part of the blob identity. This is never optional.
2. **Provider checksum:** optional, cheaply obtained from the same pinned
   object revision through metadata. Compare it with the trusted value
   captured at registration, or with the exact byte digest when the
   algorithm is the same.
3. **Structural fingerprint:** computed by the engine against a prior
   fingerprint file. It can encode structure and domain-specific equivalence.

Digest values are compared only when the algorithms are equal and both represent
whole-object digests. The provider adapter must normalize encodings to raw bytes
and canonical algorithm identifiers. Never treat an ETag, multipart-composite
checksum, provider revision token, or HTTP success status as a whole-object
checksum. Adapt unsupported or absent checksums to nil. A provided but
incomparable checksum is recorded as unavailable, not successful. A malformed
provided digest fails the operation as a connector error rather than silently
passing the gate.

### Metadata versus actual transfer

```mermaid
flowchart TD
  A[Resolve pinned artifact] --> B[Read object metadata]
  B --> C{Comparable whole-object checksum?}
  C -->|No| D[Record unavailable]
  C -->|Yes| E{Expected equals actual?}
  E -->|No| F[Record mismatch and invalidate]
  F --> X[Stop: no fingerprint job]
  E -->|Yes| G[Record match]
  G --> H[Queue verification]
  D --> H
  H --> I[Dispatch and claim request, then repeat gate]
  I --> J[Stage artifact bytes]
  J --> K{Actual digest and size match?}
  K -->|No| L[Reject transfer; fail job]
  K -->|Yes| M[Stage and validate reference fingerprint file]
  M --> N{Reference bytes match?}
  N -->|No| O[Fail job; reference unreadable or corrupt]
  N -->|Yes| P[Invoke fingerprint worker]
  P --> Q{Comparison}
  Q -->|Matched| R[Record verified]
  Q -->|Mismatched| S[Record evidence and invalidate]
  Q -->|Inconclusive or error| T[Record attempt; no new trust]
```

Metadata mismatch is evidence that the registered object at the pinned address
does not satisfy its expected checksum. It quarantines registrations sharing
that version. A mismatch during an otherwise valid fetch may instead be
transfer corruption or an adapter failure. The attempt must stop, but the
remote object is not automatically declared defective. A later retry may
succeed. A corrupt reference fingerprint file is an evidence/input failure,
not proof of a structural mismatch in the artifact.

The optional metadata gate is cheap; actual transfer verification still requires
reading every byte once. The connector computes the content digest, requested
provider digest and size while streaming to disk. The engine receives the exact
staged file only after this succeeds. This avoids computing a structural
fingerprint while the download is still untrusted and does not load large files
into the catalog memory.

`ArtifactStorage.download` must return digests computed from the bytes it wrote,
not from HEAD or catalog metadata. It must stage to the supplied new path, avoid
following a mutable location, close and flush the file, support cancellation,
and avoid mutating it after return. The catalog checks the receipt, location,
actual regular-file status and file size. It delegates cryptographic digesting
to this trusted connector; a connector that lies about actual digests violates
the trust boundary.

## Generating and verifying fingerprints

When S3 storage is configured, the server exposes these endpoints for
registered artifacts. Both requests return HTTP 202 and a `jobID` after the
catalog commits the request. Query the job for the outcome.

| Endpoint | Purpose |
| --- | --- |
| `POST /artifacts/{id}/fingerprints` | Generate the first reference. Supply a JSON body with `format` and optional `mode`. |
| `POST /artifacts/{id}/verify` | Recompute the root using the saved profile. The request needs no body. |
| `GET /fingerprint-jobs/{id}` | Read the operation, profile, status and any failure details. A generated job also returns the reference and its pinned S3 location. |
| `DELETE /fingerprint-jobs/{id}` | Cancel a queued or running job. The job remains available for inspection with status `cancelled`. |

Unknown IDs return HTTP 404. An unsupported generation profile returns HTTP
400. A missing or existing reference, conflicting active generation,
invalidation or checksum mismatch returns HTTP 409. Repeating a pending
request with the same profile returns the active job ID.

### Cancelling a job

Cancellation returns HTTP 204 once viinovi commits the cancellation and
signals the dispatcher. Repeating the request for a cancelled job also
returns 204. If another terminal outcome committed first, the server returns
409 and preserves that outcome. An unknown job returns 404.

A queued job leaves the runnable queue immediately. For a running job, the
repository clears the claim in the same transaction that records cancellation.
The dispatcher cancels the task, which interrupts S3 transfers and signals
the Rust cancellation token during computation. A late result cannot attach a
reference, change integrity or requeue the job. A new request can start
with a new job ID.

The worker may still be releasing resources when the response arrives. If
a cancelled generation reached S3, the dispatcher attempts to remove its
unattached reference version. Cleanup is best effort. A failed deletion
can leave an unreferenced object under `fingerprints/`.

### Comparison profiles

Schema 1 uses the Rust engine's 32-byte BLAKE3 structural root. The profile
stores the mode in its `algorithm` field. The default `structural` mode
preserves the format's ordering rules. For FASTA and FASTQ,
`order-independent` ignores record order. FASTA also supports
`sequence-multiset` and FASTQ supports `read-multiset`.

Supported formats are FASTA, FASTQ, JSON, JSON Lines, CSV, TSV, TOML, BED,
GFF3, GTF, VCF, BCF, NPY, NPZ, YAML, XML, GraphML, Newick, Matrix Market,
SQLite, TAR, ZIP, Arrow, Parquet, HDF5, NetCDF, SAM, BAM, CRAM, GenBank and EMBL.
Use lowercase identifiers with hyphens for `json-lines` and `matrix-market`.
CRAM files that require an external reference FASTA fail as unsupported
inputs because this profile cannot supply that reference.
[Issue #1](https://github.com/john-eevee/viinovi/issues/1) tracks API support
for registering and reusing the required FASTA.

### Reference lifecycle

Generation and verification both run the metadata gate and stage the pinned
artifact. The catalog checks the downloaded bytes before invoking the worker.
Generation publishes a small JSON file containing the profile, source digest
and structural root to `fingerprints/{jobID}.json` in S3. A conditional PUT
protects the key. A retry after a lost response can reuse the published
version only if the file's SHA-256 and size match.

The repository attaches the reference and records the `generated` outcome
in one transaction. Integrity remains unverified. Verification stages the
saved version of the reference, checks its byte identity and validates its
binding to the original artifact. Only a compatible root mismatch invalidates
the registration. A malformed reference fails the job. An incompatible
profile gives an inconclusive result. Verification never replaces a reference.

## Verification sequence

```mermaid
sequenceDiagram
  participant C as Consumer
  participant A as ArtifactCatalog
  participant R as ArtifactRepository
  participant S as ArtifactStorage
  participant D as FingerprintDispatcher
  participant W as Worker adapter
  C->>A: verify(id)
  A->>R: Read pinned artifact and immutable reference
  A->>S: Read metadata at pinned location
  alt Comparable checksum mismatch
    A->>R: Commit mismatch, quarantine and revoke active request
    A-->>C: Checksum mismatch
  else Match or unavailable
    A->>R: Commit checksum evidence and create or reuse request
    opt New request
      A->>D: submit(job)
    end
    A-->>C: Job ID
    D->>W: Deliver envelope
    W->>A: runFingerprintJob(job, using: worker)
    A->>R: Claim exact envelope
    A->>S: Repeat metadata check
    alt Comparable mismatch
      A->>R: Quarantine and supersede claim
    else Gate passes
      A->>S: Download pinned artifact
      A->>A: Check location, digest, size and expected checksum
      opt Artifact transfer valid
        A->>S: Download reference file
        A->>A: Check reference location, digest and size
      end
      alt Transfer or input error
        A->>R: Record operational failure for current claim
      else Both inputs valid
        A->>R: Recheck claim
        A->>W: Compare checked files using saved profile
        W-->>A: Comparison or operational error
        A->>R: Check token and commit outcome and integrity together
      end
    end
  end
```

Each envelope carries the job ID, pinned artifact handle, expected provider
checksum, creation time and either a generation profile or a verification
reference. The catalog stages local files only while the worker runs.

SQLite commits the request before the local dispatcher signals its consumer.
The consumer reads one queued job at a time in submission order. A bounded
notification stream coalesces wakeups. The dispatcher starts by draining
SQLite, so a crash between commit and notification cannot lose a request.
The Rust engine runs on one dedicated thread, with cancellation propagated
to the native token.

Every claim gets a fresh token. The repository checks the token and immutable
inputs after staging and in the same transaction as the verdict. Invalidation
revokes the token immediately. A late result or a duplicate completion cannot
alter the registration. Work already in progress may still use resources.

## Integrity and job state

These are independent state machines. Being verified means a particular prior
comparison matched; it does not mean the object can never change or that a new
verification attempt has completed. A successful fetch additionally checks
exact transfer bytes. A failed, cancelled or inconclusive comparison leaves
prior integrity evidence unchanged. Consumers requesting fresh verification
must require that new job's matching result before proceeding.

```mermaid
stateDiagram-v2
  [*] --> Unverified: Register
  Unverified --> Verified: Fingerprint matches
  Unverified --> Invalidated: Confirmed mismatch / manual quarantine
  Verified --> Verified: Successful re-verification
  Verified --> Invalidated: Confirmed mismatch / manual quarantine
  Invalidated --> Invalidated: Preserve first invalidation
```

```mermaid
stateDiagram-v2
  [*] --> Queued: Checksum gate passed or unavailable
  Queued --> Running: Claim
  Queued --> Cancelled: Cancellation
  Queued --> Superseded: Invalidation
  Running --> Generated: Reference published and attached
  Running --> Matched: Worker matches
  Running --> Mismatched: Worker disagrees
  Running --> Inconclusive: Unsupported comparison
  Running --> Failed: Storage or worker failure
  Running --> Cancelled: Cancellation
  Running --> Superseded: Invalidation
  Running --> Queued: Shutdown or interrupted claim recovery
```

| Situation | Operation result | Integrity |
| --- | --- | --- |
| Comparable metadata mismatch | Stop; no new fingerprint intent. If already queued, revoke it. | Invalidated |
| Checksum missing/incomparable | Record unavailable; allow exact-byte transfer check. | Unchanged |
| Transfer digest or size mismatch | Fail; do not invoke engine; investigate/retry. | Unchanged |
| Reference missing/corrupt | Fail; never treat as a comparison difference. | Unchanged |
| Reference generated | Attach immutable reference and record outcome. | Unverified |
| Actual fingerprint matches | Persist matched job. | Verified |
| Actual fingerprint differs | Persist mismatch job and evidence atomically. | Invalidated |
| Worker error, cancel or profile incompatibility | Failed, cancelled or inconclusive job. | Unchanged |
| Object revision mismatch or storage unreachable | Operational failure; no engine invocation. | Unchanged |
| Late outcome after invalidation | Reject as superseded. | Invalidated |

A confirmed checksum mismatch or manual quarantine removes the exact
location from the reuse index, invalidates its registrations and revokes
their active jobs. A structural mismatch applies only to the registration
whose reference was checked. A different S3 version with the same digest
can become eligible after successful upload verification.

## Persistence and recovery

```mermaid
erDiagram
  ARTIFACTS o|--o| ARTIFACT_UPLOADS : completes
  ARTIFACTS ||--o| FINGERPRINT_REFERENCES : binds
  ARTIFACTS ||--o{ OBSERVATIONS : records
  ARTIFACTS ||--o{ VERIFICATION_REQUESTS : requests
  FINGERPRINT_REFERENCES o|--o{ VERIFICATION_REQUESTS : verifies
  ARTIFACT_UPLOADS {
    blob id PK
    blob request
    blob artifact_id FK
  }
  VERIFIED_BLOBS {
    text storage PK
    text algorithm PK
    blob digest PK
    integer byte_count
    blob location UK
    integer has_checksum
  }
  REDUNDANT_VERSIONS {
    blob location PK
    text storage
  }
  ARTIFACTS {
    blob id PK
    blob location
    blob algorithm
    blob digest
    blob registration
    blob registered_at
    blob integrity
  }
  FINGERPRINT_REFERENCES {
    blob artifact_id PK,FK
    blob reference
  }
  OBSERVATIONS {
    integer sequence PK
    blob artifact_id FK
    blob evidence
  }
  VERIFICATION_REQUESTS {
    integer sequence PK
    blob id UK
    blob artifact_id FK
    blob reference_id FK
    blob generation_profile
    blob created_at
    blob claim
    blob outcome
    blob finished_at
  }
```

The repository enables foreign keys and migrates a fresh database to
`PRAGMA user_version` 6 in a single transaction. Version 2 adds upload
requests. Version 3 preserves existing verification rows and adds generation
profiles for jobs that precede reference attachment. Version 4 indexes
existing locations and adds the verified blob index and cleanup queue.
Version 5 records ownership, deletion deadlines, asset links and run history.
Version 6 adds a replayable status event log for workflow runs and job runs.
See the [server API](server-api.md) for identity and migration settings.
Existing registrations keep their pinned versions. Only uploads verified
through the new completion path populate the reuse index. The repository
rejects unsupported versions. Existing prototype JSON snapshots require a separate import.
The schema stores structured values as Codable JSON blobs per row and indexes
the digest algorithm and raw bytes separately. Registration IDs remain
independent for identical content. Only inspection reads the observation
history for an artifact. A verification request points to its immutable
reference, so the repository can reconstruct the same envelope on replay.

A partial unique index enforces one unfinished request per artifact. An
unfinished request with a null claim is queued. A claim marks it running.
A terminal outcome and finish time are written together and clear the claim.
Indexes support ordered history and queued-request replay.

GRDB's `DatabaseQueue` serializes access to each connection. The repository
uses asynchronous reads and writes with a five-second busy timeout. GRDB
starts write transactions with `BEGIN IMMEDIATE` to serialize competing
connections. Invariant checks and mutations run in the same transaction.
Storage, dispatcher and engine calls occur outside transactions.

Opening the database preserves running claims. The local dispatcher acquires
an exclusive advisory lock beside the catalog before recovering interrupted
claims. A second dispatcher cannot take over a live worker's jobs. Graceful
shutdown cancels in-flight computation and returns the request to the queue.
After a crash the next owner can resume it. The token check prevents stale
workers from attaching a reference or committing a verdict.

Temporary files are in per-fetch directories with restricted POSIX permissions.
The worker path discards both files on completion or failure. Cleanup is best
effort on error paths; a process crash may leave staging directories for a
future janitor. A `fetch` caller owns successful staging and must explicitly
discard it. Staging never modifies the immutable objects or reference.

## Relationship to FailFast and workflow provenance

Fingerprint verification of an existing registration answers whether that
particular artifact matches its registered reference. Workflow verification
answers a different question: did an independently rerun step produce the
expected output identity under recorded conditions?

A new output with different bytes is a new artifact/blob candidate and may
be valid in isolation. If the workflow baseline differs, the workflow
verifier marks the run diverged, blocks dependent work and preserves both
artifacts. It must not invalidate the baseline artifact solely because the
new result differs, and it must not equate a structural match with exact byte
identity. Independent experiment forks preserve their own baseline and
lineage.

## Test and integration checklist

The Swift Testing suites cover:
- Unique logical registration IDs, pinned resolution, filename-independent
  content digest and invalid registration/reference bindings.
- Comparable checksum match and mismatch, unavailable metadata, incompatible
  checksum algorithm, no download or fingerprint dispatch after mismatch.
- Optional-checksum path that still performs actual-byte verification.
- Successful verification and active-job deduplication.
- Mismatched fingerprint, immutable reference, invalidation and stopped fetch.
- Artifact/reference transfer corruption, metadata mismatch after scheduling,
  wrong object revision, and storage failure without invoking the engine.
- Worker failure, inconclusive comparison and cancellation without silently
  promoting or revoking prior integrity evidence.
- Late worker results after quarantine, with no resurrection.
- Reopening SQLite, indexed digest lookup, independent aliases, and
  preservation of references, evidence and terminal outcomes.
- Concurrent connections racing to attach, submit and claim.
- Transaction rollback on injected request and verdict failures.
- Failed submission replay, altered envelopes, recovery and stale claims.
- Corrupt files and unsupported schema versions.

The [contribution guide](https://github.com/john-eevee/Viinovi/blob/main/CONTRIBUTING.md) describes the checks to run
before submitting a change.

The S3 tests cover signed headers, version pinning, streaming SHA-256,
interrupted transfers, multipart resume, migration and concurrent completion.
Fingerprint tests cover the real Rust engine, signed publication, recovery
after publication, immutable references and incompatible profiles.

The FASTA acceptance tests import two record orders, restart the server
and import the original bytes under a new name. The renamed import skips
transfer and resolves to the original pinned blob. The reordered file has
its own digest and location. Its root differs in structural mode and
matches in order-independent mode. The tests verify each registration's
own reference and fetch the exact bytes through the reopened catalog.
They use an in-memory S3 fixture, SQLite and the Rust fingerprint engine.

Other deduplication tests cover concurrent imports, cleanup after restart,
bucket isolation, missing versions and quarantine.

## Deferred decisions

- Automatic cleanup of abandoned uploads and additional digest algorithms.
- Retention and garbage collection of unreferenced blobs.
- CRAM reference inputs, additional schemas and detailed manifest comparisons.
- Distributed worker transport and retry policies for operational failures.
- Trusted cache admission, workflow artifact contracts, provenance and
  experiment-level FailFast integration.

These are deliberate boundaries, not claims that the whole artifact foundation
or production worker subsystem is complete.
