# sign-ocp-release

Investigate OCP payload and checksum GPG signing through Konflux using a test key.

The input Trusted Artifact must contain `release-infos.json` (the promote
release_infos object), `message-digests.json` (the exact message_digests array),
and the referenced files under `to_mirror/openshift-v4/`. An empty checksum
array implements skip-mirror-binaries. Only the multiarch master checksum is
signed when it is the only multiarch path in that array; subarchitecture
checksums are covered transitively, as in promote.

The managed ReleasePlanAdmission must set `data.sign.configMapName` and
`data.ocpSigning.clientType` (`ocp` or `ocp-dev-preview`) for checksum path
validation. This prototype accepts only the redhate2etesting key; every other
key configuration is rejected, including production, beta, and multi-key configs.
The request supplies a digest-pinned `data.ocpSigning.inputArtifact` and may
set the JSON boolean `data.ocpSigning.dryRun`. Dry runs return only a plan.
The human requester is taken from Release.status.attribution.author.

Top-level payload repositories and digests must belong to the policy-verified
Snapshot. Child digests are checked against the actual registry index and
non-Linux entries are rejected. Conflicting identities for the same digest
fail rather than overwriting a signature-1 output.

Returns a Trusted Artifact containing `json_digests/sha256=.../signature-1`,
`message_digests/<original-checksum-path>.gpg`, and `signing-plan.json`.
No input signatures are reused. Missing, duplicate, unexpected-key, empty,
or unparseable signing results fail the task. The internal signing service
performs cryptographic verification before returning its results.

Both batches require gpgsign, supported by Konflux's existing generic-signing
direct signing pipeline. Each result contains the original data and its
signature, preserving the payload claim and exact checksum text.

This task does not build payloads, extract clients, generate checksums,
cosign images, or publish files to mirror.openshift.com or Google Storage.
The caller retains those responsibilities and must preserve the association
between the supplied checksum bytes and the payload that produced them.

The utils companion change must be built and its image digest pinned here
before this task can be deployed; the initial draft uses the catalog's
current utils image as an explicit integration dependency

## Parameters

| Name                     | Description                                                 | Optional | Default value                                             |
|--------------------------|-------------------------------------------------------------|----------|-----------------------------------------------------------|
| dataPath                 | Relative path to merged release data                        | No       | -                                                         |
| releasePath              | Relative path to the collected Release                      | No       | -                                                         |
| releasePlanAdmissionPath | Relative path to the collected ReleasePlanAdmission         | No       | -                                                         |
| snapshotPath             | Relative path to the policy-verified Snapshot spec          | No       | -                                                         |
| sourceDataArtifact       | Trusted Artifact containing collected release resources     | No       | -                                                         |
| pipelineRunUid           | PipelineRun UID used to label signing requests              | No       | -                                                         |
| ociStorage               | OCI repository used for Trusted Artifacts                   | Yes      | quay.io/konflux-ci/release-service-trusted-artifacts      |
| orasOptions              | Options passed to Trusted Artifact operations               | Yes      | ""                                                        |
| trustedArtifactsDebug    | Non-empty value enables Trusted Artifact debug logging      | Yes      | ""                                                        |
| dataDir                  | Directory used to restore collected release resources       | Yes      | /var/workdir/release                                      |
| taskGitUrl               | Git repository containing catalog tasks and stepactions     | Yes      | https://github.com/konflux-ci/release-service-catalog.git |
| taskGitRevision          | Catalog Git revision                                        | No       | -                                                         |
| ociArtifactExpiresAfter  | Expiration of intermediate Trusted Artifacts                | Yes      | 1d                                                        |
| signingRepo              | Repository containing the internal generic-signing pipeline | Yes      | https://gitlab.cee.redhat.com/signing/signing.git         |
| signingRevision          | Pinned revision of the internal signing tasks               | Yes      | 9b0756bc38bc547dbf575a5db1b8c001cda62c67                  |
| caTrustConfigMapName     | ConfigMap containing the trusted CA bundle                  | Yes      | trusted-ca                                                |
| caTrustConfigMapKey      | Key containing the trusted CA bundle                        | Yes      | ca-bundle.crt                                             |
