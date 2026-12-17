# Pinned RPM image

The test releases this image on every run. It is GNU hello 2.12.1, release
`265e67db`: the RPM files, the build logs, and `cg_import.json`. Tekton Chains
on `stone-stage-p01` must sign the digest. The manifest annotation
`koji.build-target` is `rhel-10.2-candidate`.

Tekton Chains on `stone-stage-p01` signed the digest in `test.env`.

```
quay.io/redhat-user-workloads-stage/dev-release-team-tenant/push-rpm-to-koji-hello@sha256:7789c6b5a717ed333d9e1bdf13897361dd5f2e202417cdd358ceb13f461960d9
```

Tags on that digest, each with an empty expiration: `stable`, `v1.0`, `v1.0.0`,
`latest`, `pinned`, `hello-2.12.1-265e67db`, and
`fdaecd4c0cf7d3d32db25e746fcaf049b6f1c88a`. There is no `quay.expires-after`
annotation. That is the same arrangement as the large-snapshot `:stable` tags.

The signature records this git identity. The Snapshot must use the same URL and
revision:

- `https://github.com/hacbs-release-tests/push-rpm-to-koji-265e67db`
- `fdaecd4c0cf7d3d32db25e746fcaf049b6f1c88a`

The commit is on branch `push-rpm-to-koji-265e67db`. Leave that git repository
in place. Leave the Quay repository as well: it belongs to component
`push-rpm-to-koji-hello` in `dev-release-team-tenant` on `stone-stage-p01`, and
deleting that component or its ImageRepository deletes the repository.

`test.env` holds the digest, the git URL, the git revision, and the Koji
target (`PINNED_RPM_IMAGE`, `PINNED_RPM_GIT_URL`, `PINNED_RPM_GIT_REVISION`,
`PINNED_KOJI_BUILD_TARGET`).

## Creating a replacement

Do this when the digest above can no longer be pulled, or when the RPM contents
or the Koji target must change.

1. Build GNU hello 2.12.1. The lookaside sources are the Fedora `hello` package
   at `https://src.fedoraproject.org/rpms/hello`.
2. Publish the RPMs and `cg_import.json` as one OCI artifact in a repository
   under `quay.io/redhat-user-workloads-stage/dev-release-team-tenant`.
3. Do not set `quay.expires-after`. Set `koji.build-target` to
   `rhel-10.2-candidate`. Set `org.opencontainers.image.source` and
   `org.opencontainers.image.revision` to the git URL and commit that will be
   signed. Set `konflux.additional-tags` to `stable,v1.0,v1.0.0,latest,pinned`.
4. Tag that digest `stable`, `v1.0`, `v1.0.0`, `latest`, and `pinned`. In the
   Quay tag list, those tags should show an empty expiration.
5. Sign the digest with Tekton Chains on stone-stage-p01. The push that Chains signs
   needs results `IMAGE_URL`, `IMAGE_DIGEST`, `CHAINS-GIT_URL`, and
   `CHAINS-GIT_COMMIT`, and the label `pipelines.appstudio.openshift.io/type=build`.
   Confirm `chains.tekton.dev/signed=true`.
6. Put the new digest, git URL, git revision, and `koji.build-target` into
   `test.env`.
