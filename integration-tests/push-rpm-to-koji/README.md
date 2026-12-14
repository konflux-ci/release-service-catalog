# push-rpm-to-koji Test

e2e for `pipelines/managed/push-rpm-to-koji/push-rpm-to-koji.yaml` on
`stone-stage-p01`. That cluster is on the Red Hat network. `stone-stg-rh01` is not.

The test does not build an RPM. Every run releases the same signed image, pinned
in `test.env`. The image is GNU hello 2.12.1-265e67db. It contains the RPMs,
`cg_import.json`, and the `koji.build-target` annotation `rhel-10.2-candidate`.
Tekton Chains on `stone-stage-p01` must sign the digest. A signature from another
cluster is rejected by the local `openshift-pipelines/public-key`.

```
quay.io/redhat-user-workloads-stage/dev-release-team-tenant/push-rpm-to-koji-hello@sha256:7789c6b5a717ed333d9e1bdf13897361dd5f2e202417cdd358ceb13f461960d9
```

Tekton Chains on `stone-stage-p01` signed this digest. How to publish and
replace it is in [rebuild-pinned-rpm.md](rebuild-pinned-rpm.md).

The release then runs `push-rpm-to-koji` (`kinit`, `CGInitBuild`, `import-cg`,
`tagBuild`).

## What the test checks

The Release succeeds, and the managed PipelineRun has a successful
`push-rpm-to-koji` TaskRun. The Snapshot image, git URL, and git revision match
the pin in `test.env`.

`koji_target` in `test.env` is `rhel-10.2-candidate`. A draft import retags
that destination to `rhel-10.2-draft`. `konflux-release-e2e` needs
content-generator import and tag rights for that target on brew-stage.

## Keytab

Secret `konflux-release-e2e-brew-stage` (key `base64_keytab`) is in
`vault/managed-secrets.yaml`. The test decrypts that file and applies the
Secret in `managed-release-team-tenant`. The push task base64-decodes that key.
The same keytab is used; it is not tied to a cluster.

The push task image is `push_pipeline_image` in `test.env`.

## PR / catalog testing

Run this suite on `stone-stage-p01`. The in-cluster runner uses whatever cluster
it is started on. `managed-release-team-tenant` on `stone-stg-rh01` has no route
to brew-stage.

`find_release_pipelines_from_pr.sh` selects this suite when `push-rpm-to-koji`
changes.

## IntegrationTestScenario

An IntegrationTestScenario on `stone-stage-p01` is still required for automatic
runs. Not in the periodic suite list.
