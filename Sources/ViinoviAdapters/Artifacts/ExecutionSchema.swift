import GRDB

extension Database {
  static let executionSchema = """
    CREATE TABLE asset_owners (
      id BLOB PRIMARY KEY NOT NULL,
      owner TEXT NOT NULL,
      delete_after REAL,
      expired INTEGER NOT NULL DEFAULT 0,
      removed INTEGER NOT NULL DEFAULT 0
    );
    CREATE INDEX owner_assets ON asset_owners(owner, delete_after);
    CREATE TABLE asset_links (
      historical BLOB NOT NULL REFERENCES artifacts(id),
      replacement BLOB NOT NULL REFERENCES artifacts(id),
      kind TEXT NOT NULL,
      PRIMARY KEY(historical, replacement)
    );
    CREATE INDEX replacement_links ON asset_links(replacement);
    CREATE TABLE workflows (
      id TEXT PRIMARY KEY NOT NULL, owner TEXT NOT NULL, definition BLOB NOT NULL
    );
    CREATE TABLE jobs (
      id TEXT PRIMARY KEY NOT NULL, workflow TEXT NOT NULL REFERENCES workflows(id),
      step TEXT NOT NULL, UNIQUE(workflow, step)
    );
    CREATE TABLE runs (
      id TEXT PRIMARY KEY NOT NULL, workflow TEXT NOT NULL REFERENCES workflows(id),
      target TEXT REFERENCES jobs(id), inputs BLOB NOT NULL, bound BLOB, status TEXT NOT NULL,
      created REAL NOT NULL, started REAL, finished REAL, detail TEXT, result BLOB
    );
    CREATE TABLE job_runs (
      id TEXT PRIMARY KEY NOT NULL, run TEXT NOT NULL REFERENCES runs(id),
      job TEXT NOT NULL REFERENCES jobs(id), status TEXT NOT NULL,
      created REAL NOT NULL, started REAL, finished REAL, detail TEXT, blocked_by TEXT,
      inputs BLOB, result BLOB, UNIQUE(run, job)
    );
    CREATE INDEX job_history ON job_runs(job);
    CREATE INDEX runnable_jobs ON job_runs(status);
    CREATE TABLE dependencies (
      parent TEXT NOT NULL REFERENCES job_runs(id), child TEXT NOT NULL REFERENCES job_runs(id),
      PRIMARY KEY(child, parent)
    );
    CREATE INDEX successors ON dependencies(parent);
    CREATE TABLE asset_usage (
      asset BLOB NOT NULL REFERENCES artifacts(id), run TEXT NOT NULL REFERENCES runs(id),
      execution TEXT REFERENCES job_runs(id), role TEXT NOT NULL,
      port TEXT NOT NULL, name TEXT NOT NULL
    );
    CREATE INDEX usage_by_asset ON asset_usage(asset);
    CREATE INDEX usage_by_run ON asset_usage(run);
    """
}
