"""Report coverage for the application module, excluding SwiftPM dependencies."""

import argparse
import json
from pathlib import Path
import subprocess


def line_coverage():
    path = subprocess.check_output(
        ["swift", "test", "--force-resolved-versions", "--show-codecov-path"], text=True
    ).strip()
    source = Path("Sources/Stemma").resolve()
    with open(path, encoding="utf-8") as report:
        files = json.load(report)["data"][0]["files"]

    lines = {
        str(Path(item["filename"]).relative_to(source)): item["summary"]["lines"]
        for item in files
        if Path(item["filename"]).is_relative_to(source)
    }
    total = sum(item["count"] for item in lines.values())
    covered = sum(item["covered"] for item in lines.values())
    if not total:
        raise SystemExit("No executable lines found in Sources/Stemma")

    result = {"covered": covered, "total": total, "files": lines}
    output = Path(".build/reports/coverage.json")
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    print(f"Line coverage: {covered}/{total} ({covered / total:.2%})")
    if covered * 100 < total * 80:
        raise SystemExit("Line coverage must reach 80%")


def lint_score():
    files = {Path("Package.swift").resolve()}
    for directory in ("Sources", "Tests"):
        files.update(path.resolve() for path in Path(directory).rglob("*.swift"))
    result = subprocess.run(
        ["swiftlint", "lint", "--strict", "--quiet", "--reporter", "json"],
        capture_output=True,
        text=True,
    )
    if result.stderr:
        print(result.stderr, end="")
    violations = json.loads(result.stdout)
    affected = {Path(item["file"]).resolve() for item in violations}
    clean = len(files - affected)
    print(f"Lint-free files: {clean}/{len(files)} ({clean / len(files):.2%})")
    for item in violations:
        print(f"{item['file']}:{item['line']}: {item['reason']} ({item['rule_id']})")
    if result.returncode or violations:
        raise SystemExit("SwiftLint must report zero violations")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--score", action="store_true")
    args = parser.parse_args()
    if args.score:
        lint_score()
    else:
        line_coverage()
