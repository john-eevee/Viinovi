import GRDB

extension Database {
  /// Events commit or roll back with the state they describe, including bulk updates.
  static let runEventSchema = """
    CREATE TABLE run_events (
      sequence INTEGER PRIMARY KEY AUTOINCREMENT,
      owner TEXT NOT NULL, workflow TEXT NOT NULL, run TEXT NOT NULL,
      job TEXT, execution TEXT, step TEXT, status TEXT NOT NULL, blocked_by TEXT,
      recorded REAL NOT NULL DEFAULT (unixepoch('subsec'))
    );
    CREATE INDEX owner_events ON run_events(owner, sequence);
    CREATE INDEX workflow_events ON run_events(owner, workflow, sequence);
    CREATE INDEX run_events_by_run ON run_events(run, sequence);
    CREATE INDEX event_age ON run_events(recorded);

    \(statusTriggers(table: "runs", insert: """
      INSERT INTO run_events(owner, workflow, run, status)
      SELECT owner, NEW.workflow, NEW.id, NEW.status FROM workflows WHERE id = NEW.workflow;
      """))
    \(statusTriggers(table: "job_runs", insert: """
      INSERT INTO run_events(owner, workflow, run, job, execution, step, status, blocked_by)
      SELECT w.owner, j.workflow, NEW.run, NEW.job, NEW.id, j.step, NEW.status, NEW.blocked_by
      FROM jobs j JOIN workflows w ON w.id = j.workflow WHERE j.id = NEW.job;
      """))
    """

  private static func statusTriggers(table: String, insert: String) -> String {
    """
    CREATE TRIGGER \(table)_created AFTER INSERT ON \(table) BEGIN
      \(insert)
    END;
    CREATE TRIGGER \(table)_changed AFTER UPDATE OF status ON \(table)
    WHEN NEW.status != OLD.status BEGIN
      \(insert)
    END;
    """
  }
}
