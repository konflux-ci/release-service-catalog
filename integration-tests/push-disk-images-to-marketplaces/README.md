# push-disk-images-to-marketplaces E2E Test

Integration test for the `push-disk-images-to-marketplaces` managed pipeline, which exercises the
`marketplacesvm-push-disk-images` task to publish VM disk images to cloud marketplaces (AWS, Azure).

## Status

This test is currently **optional** (`test.appstudio.openshift.io/optional: 'true'`). It will be
promoted to required once the stage infrastructure is in place (marketplace credentials, starmap
mappings) and the vault secrets are set up.

The companion `konflux-release-data` change registers it for both applications, in
`staging/tenants-config/cluster/stone-stg-rh01/tenants/konflux-release-service-tenant/its/push_disk_images_to_marketplaces_e2e_test_integration_test_scenario.yaml`:

- `push-disk-images-to-marketplaces-e2e-test` on `release-service-catalog`
- `utils-push-disk-images-to-marketplaces-e2e-test` on `release-service-utils`

## What it tests

Creates one Snapshot with two components that both pin the same signed `disk.vhd.gz`, then creates
a Release. That exercises `marketplacesvm-push-disk-images` with two disk mappings in a single
TaskRun (the pipeline default `concurrentLimit` is 3, so both components run in one wave). The
suite verifies the Snapshot pins that digest, the publisher ran with `--pre-push`, and Azure
reported `Upload finished` for each mapped VHD.

### Pinned disk

The disk is one `build-vm-image` artifact, built once on `stone-stg-rh01` and signed by Tekton
Chains. The Snapshot uses the digest, not the tag:

`quay.io/redhat-user-workloads-stage/dev-release-team-tenant/marketplace-disk-2344@sha256:afaf86a041554348bce2678b23c76799529cbb285418edfce82d01bd0aa76e24`

`source.git.url` and `source.git.revision` are the git identity in that signature. The Snapshot
sets `skip-build` and `skip-idempotency` so later runs release this digest again. The mapping
source is `disk.vhd.gz`. The destination filename still ends in `.vhd`, so the task keeps image
type VHD after it gunzips the artifact.

To build a replacement disk, follow [rebuild-pinned-disk.md](rebuild-pinned-disk.md).

The `marketplacesvm-push-disk-images` task then:
1. Pulls the artifact with `oras pull`
2. Requires the mapped `disk.vhd.gz` file
3. Gunzips it and publishes a `.vhd` to the configured marketplace mapping
4. Runs `pubtools-marketplacesvm` with `cloudMarketplacesPrePush: true`

## Infrastructure requirements

Before this test can run, the following must be in place:

### Cloud marketplace secrets in managed namespace

The suite vault creates `marketplacesvm-test-secret-${component_name}` in
`managed-release-team-tenant`. Each key is a JSON file with `marketplace_account` and `auth`:
https://release-engineering.github.io/pubtools-marketplacesvm/common/credentials.html#auth-format

### Starmap mapping configuration

The `ReleasePlanAdmission` includes `starmap` mapping configuration for both test components,
defining which marketplaces and regions to publish to. With `cloudMarketplacesPrePush: "true"`,
the test performs a pre-push (dry run) that does not publish to production marketplaces.

## Vault files

The `vault/` files must be ansible-vault encrypted before committing:

```bash
ansible-vault encrypt vault/tenant-secrets.yaml vault/managed-secrets.yaml
```

The shared test runner decrypts both files. The managed vault holds the marketplace credentials
and registry pull secrets used by this release.

## Jira

[RELEASE-2344](https://redhat.atlassian.net/browse/RELEASE-2344)
