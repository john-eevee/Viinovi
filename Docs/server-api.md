# Viinovi server API

The server listens on `127.0.0.1`. With storage disabled, `GET /health` returns
`ok`. Enable a versioned S3 bucket and an OpenID Connect provider to serve the
other routes. See the [storage requirements](artifact-catalog.md#configuration).

## Deployment

Set `VIINOVI_CONFIG` to a Pkl module amending `Config/ServerConfig.pkl`.
Supply the existing AWS credentials through the server environment. For example,
a module in the repository root can use these settings.

```pkl
amends "Config/ServerConfig.pkl"

storage = new S3Storage {
  endpoint = "http://127.0.0.1:9000"
  bucket = "research"
  catalogPath = "catalog.sqlite"
}

identity = new Identity {
  issuer = "https://login.example.org/realms/research"
  audience = "viinovi"
  algorithms = new { "RS256" }
  legacySubject = "existing-account-subject"
}

deletionGraceSeconds = 604800
eventRetentionSeconds = 604800
```

Set the issuer to the exact HTTPS issuer in the provider metadata. Configure the
provider to issue signed JWT access tokens with `typ` equal to `at+jwt` or
`application/at+jwt`, a key ID, an expiry, the API audience and a subject.
Supported algorithms are RS256, RS384, RS512, ES256, ES384 and ES512. The server
fetches discovery and signing keys over HTTPS. Keys are cached for five minutes,
with earlier refresh on an unknown key ID after a ten-second interval.

Send `Authorization: Bearer <access token>` with each request. The issuer and
subject identify the owner. An email address change does not affect ownership.
Before upgrading, set `legacySubject` to the account that should own the existing
registrations and pending uploads. The version 5 migration assigns those records
once. A later change to this setting does not transfer ownership.

To execute jobs on Linux x86-64, add a runner with absolute paths. The workspace
must exist and be writable by the server. Map each declaration to a prepared guest
with the viinovi agent. The example uses one guest for both declarations.

```pkl
runner = new Runner {
  qemu = "/usr/bin/qemu-system-x86_64"
  virtiofsd = "/usr/lib/virtiofsd"
  workspace = "/srv/viinovi/work"
  timeoutSeconds = 600
  images {
    ["images/analysis.img"] {
      kernel = "/srv/viinovi/kernel"
      initramfs = "/srv/viinovi/guest.cpio.gz"
    }
  }
  builds {
    ["build/reporting.pkl"] {
      disk = "/srv/viinovi/reporting.img"
    }
  }
}
```

With no runner, clients can register and inspect workflows and read history.
Starting a run returns 503. A missing image or build mapping returns 422.

## Submit and run a graph

`POST /workflows` accepts a JSON object containing `entrypoint` and `files`.
Each file maps a relative path to UTF-8 text. Include imported modules and
scripts in the bundle. The server confines file imports to the uploaded directory.
Requests are limited to 8 MiB and individual scripts to 1 MiB.

For the bundled sequence example, use the following command from the repository
root with `VIINOVI_TOKEN` set to an access token.

```sh
jq -n --rawfile workflow Examples/workflow.pkl --rawfile schema Config/workflow/Workflow.pkl \
  --rawfile script Examples/clean.sh \
  '{entrypoint:"workflow.pkl", files:{"workflow.pkl":($workflow | sub("../Config/workflow/";"schema/")),
    "schema/Workflow.pkl":$schema, "clean.sh":$script}}' |
curl -sS -H "Authorization: Bearer $VIINOVI_TOKEN" -H 'Content-Type: application/json' \
  --data-binary @- http://127.0.0.1:8080/workflows
```

The 201 response includes a revision UUID in `workflowID` and a map of step names
to stable job IDs in `jobs`. Each submission creates a new revision.

Upload the input through the [artifact upload API](artifact-catalog.md#start-an-upload).
Send this body to `POST /workflows/{workflowID}/runs` for all steps or
`POST /jobs/{jobID}/runs` for a target and its upstream dependencies.

```json
{"inputs":{"raw":{"a.fa":"6572fe7f-82c3-4edf-9239-74468fbf4b32",
                  "b.fa":"437bb135-f5d1-4297-acf1-f323ee89f3db"}}}
```

Use your own artifact UUIDs. Each port maps basenames to registered artifacts.
For the full sequence example supply at least two files so the report script
receives a directory at `/viinovi/in/data`.
A targeted run requires only the external ports feeding its selected steps.
The 202 response includes `runID`, a `jobRuns` map keyed by job ID and `statusURL`.
For example, targeting `stats` schedules `clean` and `stats` once each.

| Request | Response |
| --- | --- |
| `GET /workflows`, `GET /workflows/{id}` | Revisions, graph, ports and resolved programs |
| `GET /jobs?workflowID=…`, `GET /jobs/{id}` | Stable step identities, dependencies and latest status |
| `GET /runs?workflowID=…&targetJobID=…&status=…`, `GET /runs/{id}` | Run history, selected graph, input bindings and job run states |
| `GET /jobs/{id}/runs?status=…`, `GET /job-runs/{id}` | Step history and individual execution details |
| `GET /runs/{id}/result`, `GET /job-runs/{id}/result` | Recorded evidence in `result` and current availability in `assets` |
| `DELETE /runs/{id}`, `DELETE /job-runs/{id}` | Cancel unfinished work and preserve history |

A job waits for its dependencies, queues, runs and then succeeds, fails or is
cancelled. A failure or individual cancellation blocks downstream jobs. Independent
branches can finish. A successful job result stays readable even if the run fails.
The worker commits output evidence before releasing dependents. On restart it marks
interrupted jobs failed and resumes eligible queued jobs. Start a new run to repeat
an interrupted step.

## Follow live status

Use a bearer token with either Server-Sent Events endpoint.

| Request | Stream |
| --- | --- |
| `GET /runs/{runID}/events` | One run and its jobs. Closes after the terminal status. |
| `GET /runs/events?workflowID=…` | Active and future runs of one workflow revision. |
| `GET /runs/events` | All active and future runs owned by the caller. |

For example, follow the run ID from a 202 response.

```sh
curl -N -H "Authorization: Bearer $VIINOVI_TOKEN" \
  "http://127.0.0.1:8080/runs/$RUN_ID/events"
```

The first `snapshot` contains a `runs` array. Each entry contains `workflowID`,
`runID`, `status` and `jobs`. A job includes `jobID`, `jobRunID`, `step`,
`status` and, when blocked, `blockedBy`. A single-run snapshot includes the
requested run even if it has finished. The other feeds start with unfinished runs.

Each subsequent `job-run.status` or `run.status` event carries the affected IDs,
the new status and `recordedAt`. A job event also includes the step name.
Read the result from the existing result endpoint after success.

Save each SSE `id` after processing its event. On reconnect, send the last ID
as `Last-Event-ID` on the same URL. The server replays later committed changes
in order. IDs can have gaps. Set `eventRetentionSeconds` to a positive integer
to control replay history. The default is 604800 seconds (seven days). Cleanup
checks for expired events at startup and every minute.
An expired or out-of-scope cursor produces a fresh snapshot. A malformed cursor
returns 400. A single-run stream already at its terminal event returns 204.

The server sends a heartbeat comment during idle periods and closes the stream
when the access token expires. Reconnect with a fresh token and the last ID.
In browsers, use streaming `fetch` to send the authorization header.

## Manage assets

| Request | Response |
| --- | --- |
| `GET /artifacts?state=active&sha256=…` | Registrations filtered by state and optional 64-digit hex digest |
| `GET /artifacts/{id}` | Registration, integrity, fingerprint, observations and replacement |
| `GET /artifacts/{id}/content` | Verified pinned bytes as a streamed attachment |
| `POST /artifacts/{id}/checksum` | Recorded metadata checksum verdict |
| `GET /fingerprint-jobs?status=…`, `GET /artifacts/{id}/fingerprint-jobs` | Fingerprint history |
| `DELETE /artifacts/{id}` | Schedule removal and receive `deleteAfter` |
| `POST /artifacts/{id}/restore` | Undo before the deadline |
| `GET /artifacts/{id}/usage` | Run and job run IDs, roles, ports and filenames |
| `GET /artifacts/{id}/matches` | Historical matches for a current asset |
| `POST /artifacts/{id}/links` | Approve a structural match with `{"historicalID":"…"}` |

The server keeps one stable ID per job in a revision. A run never changes
the stored revision or overwrites a prior execution.

Only the owner can schedule or undo deletion. Use `state=pendingDeletion` to list
recoverable assets and `state=deleted` for expired records. The default grace
period is seven days. A pending asset is unavailable for new work. Deletion
returns 409 while an unfinished run or fingerprint job needs it.

The cleanup worker checks deadlines every minute and retries versioned deletion
after failures. Shared bytes stay available to other registrations until the
last one expires. Retained evidence includes the original digest, fingerprint
file and usage. A returning byte-identical asset reconnects automatically within
the same account. A structural match requires an explicit link. Run results
preserve the original pinned handles.

List responses contain `items` and, when more records are available, `nextCursor`.
Pass that value as `cursor` with the same filters. The default `limit` is 50 and
the maximum is 100. A match page can be empty while the cursor advances through
historical candidates. Invalid credentials return 401, unknown or foreign IDs
return 404, and unavailable results return 409.
