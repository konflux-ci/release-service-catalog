"""Mock the managed CSPv2 task."""

from __future__ import annotations

import os
from pathlib import Path


def main() -> int:
    """Validate task inputs and write successful InternalRequest results."""
    expected_inputs = {
        "PARAM_PIPELINERUN_UID": "test-pipeline-run-uid",
        "PARAM_TASK_GIT_URL": "https://example.invalid/catalog.git",
        "PARAM_TASK_GIT_REVISION": "test-revision",
        "PARAM_REQUEST_TIMEOUT": "600",
    }
    for name, expected in expected_inputs.items():
        if os.environ.get(name) != expected:
            raise SystemExit(f"Unexpected {name}: {os.environ.get(name)}")

    task_run_uid = os.environ.get("PARAM_TASKRUN_UID", "")
    if not task_run_uid:
        raise SystemExit("PARAM_TASKRUN_UID must be set")

    Path(os.environ["RESULT_PUSH_RESULT"]).write_text("Success", encoding="utf-8")
    Path(os.environ["RESULT_EXPECTED_CHECKSUM"]).write_text(
        "test-expected-checksum",
        encoding="utf-8",
    )
    Path(os.environ["RESULT_ACTUAL_CHECKSUM"]).write_text(
        "test-actual-checksum",
        encoding="utf-8",
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
