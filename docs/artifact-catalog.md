# Artifact Catalog

Stemma · Module 01 · Artifact foundation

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
| Fingerprint job | Durable intent to compare one registered artifact with its saved reference. Contains both immutable identities. |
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
| Catalog | Resolve pinned inputs, apply checksum and transfer checks, request verification, interpret comparison results |
| Repository | Store records and evidence, enforce one-time reference binding, serialize claims and commit verdicts |
| Storage | Read metadata, stream the specified revision and compute actual-byte receipts |
| Dispatcher | Submit envelopes, handle duplicate delivery and replay committed requests |
| Worker | Compare checked files using the supplied profile and report a match, mismatch or inconclusive result |

### Sources

- `Artifact.swift` defines identity, references, integrity and observations.
- `ArtifactCatalog.swift` coordinates storage, dispatch and verification.
- `ArtifactStorage.swift` defines the storage and staging contracts.
- `FingerprintJob.swift` defines the dispatcher, worker and job envelope.
- `ArtifactRepository.swift` defines persistence and claim operations.
- `SQLiteArtifactRepository.swift` and `SQLiteVerification.swift` implement
  the repository using GRDB.swift. `ArtifactSchema.swift` defines the
  versioned schema and migration.
- `Tests/StemmaTests/Artifacts/` exercises SQLite with test storage,
  dispatch and worker implementations.

The artifact types are module-internal because the current Stemma package is
a server executable with no published catalog library API. They are available
to other Stemma modules and the test target via `@testable import Stemma`.

## Operation contract

| Operation | Result and effects |
| --- | --- |
| `register(registration)` | Registers an already-published immutable blob, allocates a logical ID and records expected checksum/reference if provided. Starts unverified. No remote write. |
| `inspect(id)` | Returns the record including invalidation evidence. Works even after invalidation. |
| `resolve(id)` | Returns the pinned handle; rejects unknown/invalidated IDs. No network or proof of trust. |
| `checksum(id)` | Reads pinned metadata only. Returns matched, unavailable or mismatched. Confirmed comparable mismatch records evidence and invalidates the registration. No fingerprint job is started. |
| `fetch(id)` | Runs the checksum gate, downloads to private staging, checks actual exact byte digest and size, and optionally verifies the expected provider checksum. Returns a staged file or throws. Does not itself establish structural verification. |
| `attachFingerprint(reference, to: id)` | Explicit one-time initial reference attachment. Does not mark verified. Rejects incompatible target digest, invalidated artifact and any overwrite. |
| `fingerprint(id)` | Require a reference, check metadata, persist the evidence and request together, then submit the newly created envelope. Concurrent requests share the active job ID. |
| `verify(id)` | Same operation as `fingerprint(id)`. Returns a job ID. |
| `runFingerprintJob(job, using: worker)` | Worker entry point. Claim the exact envelope, stage and check both inputs, compare and commit the result. |
| `repository.lookup(digest:)` | Return all matching logical IDs, including quarantined aliases. |
| `repository.job(id)` / `repository.jobs(for: id)` | Inspect one attempt or the history of a registration in submission order. |
| `invalidate(id, reason:)` | Quarantines the registration, preserves the first invalidation reason, revokes active jobs. Does not delete bytes or references. Idempotent. |

The application supplies a writable database path, storage and dispatcher.
The parent directory must exist. SQLite headers and the library are required
at build time. On Ubuntu install `libsqlite3-dev`.

```swift
let repository = try SQLiteArtifactRepository(path: catalogURL.path)
let catalog = ArtifactCatalog(
  repository: repository, storage: storage, dispatcher: dispatcher
)
let id = try await catalog.register(registration)
let jobID = try await catalog.verify(id)

// On delivery, the worker adapter passes the submitted envelope to the catalog.
let result = try await catalog.runFingerprintJob(envelope, using: worker)
```

Consumers requiring fresh verification should inspect `repository.job(jobID)`
and require `.matched`. Use `catalog.inspect(id)` for the current integrity
and evidence. Run CPU-intensive comparisons on a bounded execution resource.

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
does not satisfy its expected checksum. It quarantines that registration. A
mismatch in the bytes obtained during an otherwise valid fetch may instead be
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

## Reference fingerprint lifecycle

The catalog never establishes a reference as a side effect of verification.

A future ingestion/initial fingerprint worker can create a reference by:

1. Importing or computing a new immutable blob and calculating its exact content
   digest, size and optional storage checksum.
2. Publishing that blob through the storage connector and registering it.
3. Computing the initial structural fingerprint using the selected format,
   algorithm and schema version. Persist the fingerprint as a separate
   immutable object and compute its own exact byte digest and size.
4. Registering the reference at initial registration, or submitting it once
   through `attachFingerprint`. A reference must identify the registered
   artifact's exact byte digest. It starts unverified.
5. Running an independent verification if a verified state is needed.

A subsequent verification can never replace the existing reference, even if a
new worker version produces a different fingerprint. Unsupported schema or
algorithm must yield an inconclusive result or an operational error, not a
mismatch. Architecture changes requiring a new reference are explicit new
registrations or future migration/lineage operations, not silent overwrites.

The catalog's fingerprint worker interface is verification-only; reference
generation, upload and format-aware comparison implementation belong to the
already developed fingerprint engine and its future adapter.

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
checksum, immutable reference and creation time. The submission carries
identities rather than local staging paths. The worker adapter stages the
inputs through the catalog before invoking the comparison engine.

SQLite commits the request before dispatch. Only the creating caller submits
it. A submission error reaches that caller and leaves the request available
for replay. A subsequent verification can return the existing ID while
delivery is pending. The dispatcher must call `replayQueued(from:)` at startup
and after failed handoffs. This also covers a crash between commit and submit.
A replay can deliver an already submitted envelope, so the transport should
deduplicate by job ID. The repository accepts only one claim for a queued
request, even if two workers receive the same envelope.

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
  Queued --> Superseded: Invalidation
  Running --> Matched: Worker matches
  Running --> Mismatched: Worker disagrees
  Running --> Inconclusive: Unsupported comparison
  Running --> Failed: Storage or worker failure
  Running --> Cancelled: Cancellation
  Running --> Superseded: Invalidation
  Running --> Queued: Explicit recovery of interrupted claim
```

| Situation | Operation result | Integrity |
| --- | --- | --- |
| Comparable metadata mismatch | Stop; no new fingerprint intent. If already queued, revoke it. | Invalidated |
| Checksum missing/incomparable | Record unavailable; allow exact-byte transfer check. | Unchanged |
| Transfer digest or size mismatch | Fail; do not invoke engine; investigate/retry. | Unchanged |
| Reference missing/corrupt | Fail; never treat as a comparison difference. | Unchanged |
| Actual fingerprint matches | Persist matched job. | Verified |
| Actual fingerprint differs | Persist mismatch job and evidence atomically. | Invalidated |
| Worker error, cancel or profile incompatibility | Failed, cancelled or inconclusive job. | Unchanged |
| Object revision mismatch or storage unreachable | Operational failure; no engine invocation. | Unchanged |
| Late outcome after invalidation | Reject as superseded. | Invalidated |

A confirmed mismatch quarantines the logical registration. Independently
registered logical artifacts/aliases must still use the checksum and byte
gates when fetched; this module does not yet maintain a global blob-level
quarantine index. If such an index is added, evidence must remain scoped to
the exact affected storage revision and expected digest, not all structurally
equivalent objects.

## Persistence and recovery

```mermaid
erDiagram
  ARTIFACTS ||--o| FINGERPRINT_REFERENCES : binds
  ARTIFACTS ||--o{ OBSERVATIONS : records
  FINGERPRINT_REFERENCES ||--o{ VERIFICATION_REQUESTS : verifies
  ARTIFACTS {
    blob id PK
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
    blob created_at
    blob claim
    blob outcome
    blob finished_at
  }
```

The repository enables foreign keys and migrates a fresh database from
`PRAGMA user_version` 0 to 1 in a single transaction. It rejects unsupported
versions. Existing prototype JSON snapshots require a separate import.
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

Opening the database preserves running claims because a second connection
can coexist with live workers. After confirming a worker has stopped, the
dispatcher can obtain its claim with `runningClaim(for:)`, call
`requeueInterrupted(_:)` and replay queued requests. Recovery checks the
old token so a delayed recovery cannot revoke a newer claim.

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

Run the repository's normal checks:

```sh
mise run fmt
mise run build
mise run test
mise run lint
mise run check
```

A real integration suite remains necessary once storage and fingerprint
adapters exist: import equal FASTA bytes twice into a content-addressed store,
import byte-distinct but structurally equivalent files, use true digests,
inject corrupted and interrupted downloads, verify both staged receipt and
fingerprint-file integrity, and exercise dispatcher concurrency with the actual
engine. The current test doubles are not cryptographic or worker-engine
implementations.

## Deferred decisions

- Concrete object-storage connector, supported checksums and streaming digest
  implementation; no new dependency was selected in this module.
- Immutable content-addressed import and object lifecycle management.
- Fingerprint-reference generation and publication adapter, selected profiles,
  engine protocol, and actual comparison implementation.
- Persistent worker transport, lease/retry/backoff policy, worker cancellation,
  queue capacity and automated recovery of abandoned claims.
- Trusted cache admission, workflow artifact contracts, provenance and
  experiment-level FailFast integration.
- Blob-level quarantine across aliases, migration/re-registration and retention.

These are deliberate boundaries, not claims that the whole artifact foundation
or production worker subsystem is complete.
