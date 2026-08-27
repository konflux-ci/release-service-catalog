"""Mock external I/O for gpg-sign-and-push-to-cdn-task unit tests."""

from __future__ import annotations

import io
import json
import tarfile
from pathlib import Path
from unittest.mock import patch

from release_service_utils.helpers import skopeo
from release_service_utils.helpers.cdn import cdn
import publish_to_cgw_wrapper


def _mock_skopeo_copy(src, dest_dir, **kwargs):
    dest = Path(dest_dir)
    dest.mkdir(parents=True, exist_ok=True)
    manifest = {
        "schemaVersion": 2,
        "config": {
            "mediaType": "application/vnd.docker.container.image.v1+json",
            "size": 100,
            "digest": "sha256:fakeconfig",
        },
        "layers": [
            {
                "mediaType": "application/vnd.docker.image.rootfs.diff.tar.gzip",
                "size": 200,
                "digest": "sha256:fakelayer",
            }
        ],
    }
    (dest / "manifest.json").write_text(json.dumps(manifest))

    data = b"fake-binary-content"
    with tarfile.open(dest / "fakelayer", "w:gz") as layer:
        member = tarfile.TarInfo("releases/test-binary-linux-amd64.tar.gz")
        member.size = len(data)
        layer.addfile(member, io.BytesIO(data))


def _mock_oras_blob_fetch(pull_spec, archive, auth_file):
    pull_dir = Path(archive).parent / "fixture"
    pull_dir.mkdir()
    sig_dir = pull_dir / "signatures"
    sig_dir.mkdir(parents=True, exist_ok=True)
    (sig_dir / "test-binary-linux-amd64.tar.gz.sig").write_bytes(b"fake-signature")
    results = {
        "results": [
            {
                "file": "/releases/test-binary-linux-amd64.tar.gz",
                "signature_file": "signatures/test-binary-linux-amd64.tar.gz.sig",
            }
        ]
    }
    (pull_dir / "results.json").write_text(json.dumps(results))
    with tarfile.open(archive, "w:gz") as tar:
        tar.add(pull_dir, arcname=".")


patch.object(skopeo, "copy", side_effect=_mock_skopeo_copy).start()
patch.object(
    cdn, "create_exodus_conf", side_effect=lambda *a, **kw: None
).start()
patch.object(
    cdn, "push_files_to_cdn", side_effect=lambda *a, **kw: None
).start()
patch(
    "release_service_utils.helpers.oras_utils.oras_blob_fetch",
    side_effect=_mock_oras_blob_fetch,
).start()
patch.object(
    publish_to_cgw_wrapper, "process_component", side_effect=lambda **kw: None
).start()
