"""Mock the internal CSPv2 task."""

from __future__ import annotations

import os
from pathlib import Path

SUCCESS_CHECKSUM = "4e33d61fffa32a8ad405912143a1a8500ab2b7708a8958cad351ad3c3f475a7b"


def main() -> int:
    """Write successful checksum results for the test artifact reference."""
    artifact_ref = os.environ["PARAM_ARTIFACT_REF"]
    if artifact_ref != "quay.io/test/cspv2-artifact:success":
        raise SystemExit(f"Unexpected artifact reference: {artifact_ref}")

    Path(os.environ["RESULT_EXPECTED_CHECKSUM"]).write_text(
        SUCCESS_CHECKSUM,
        encoding="utf-8",
    )
    Path(os.environ["RESULT_ACTUAL_CHECKSUM"]).write_text(
        SUCCESS_CHECKSUM,
        encoding="utf-8",
    )
    Path(os.environ["RESULT_RESULT"]).write_text("Success", encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
