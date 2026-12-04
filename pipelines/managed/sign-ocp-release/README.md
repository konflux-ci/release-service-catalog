# sign-ocp-release pipeline

Investigate moving OCP payload and checksum signing flows to Konflux.

ProdSec prefers the managed Konflux signing flow over maintaining signing
orchestration in ART. This prototype explores that option with the
redhate2etesting key only. It does not enable a production signing migration.

Verifies access to release resources and InternalRequests, collects release
data, and strictly verifies the Snapshot with Conforma before signing.
Uses the sign-ocp-release task to return promote-compatible signature files.
The final payload images must already be in the Snapshot under their final
repository and digest, with provenance satisfying the selected policy.
Existing oc-adm-release-new payloads cannot be assumed to meet that policy.

## Request and managed configuration

Set these fields in Release.spec.data (the artifact reference is an example):

```yaml
ocpSigning:
  inputArtifact: oci://quay.io/example/signing-input@sha256:<64-hex-digest>
  dryRun: false
```

The ReleasePlanAdmission owns the key and client policy:

```yaml
sign:
  configMapName: hacbs-signing-pipeline-config-staging-e2e
ocpSigning:
  clientType: ocp
```

Only the redhate2etesting key is accepted, for both client directory layouts.
The signing ConfigMap must provide that test key and its stage Kerberos settings.
The Release must have a human attribution author for signing-service audit.
The pipeline result sourceDataArtifact identifies the signature output.

## Promote integration

Export release_infos and the exact message_digests list after client
extraction. Preserve each release's metadata.version, including the legacy
4.11 multi suffix. Do not recursively discover or regenerate checksum files.
For skip-mirror-binaries, supply an empty checksum list. For skip-signing,
do not create this Release. Keep the existing acceptance timing, cosign
signing, and S3/Google Storage publication in the caller. Unsigned dry-run
plans must never be passed to the signature publisher.

## Deployment prerequisites

Requires the companion utils implementation and an updated utils image pin.
The managed admission and pipeline/service-account allowlists must permit
this pipeline. Stage signing with redhate2etesting and an OCP consumer
verification check are required before moving ART's direct signing into Konflux.
Neither managed admission changes nor a Jenkins integration is included

## Parameters

| Name                            | Description                                                                                                                        | Optional | Default value                                             |
|---------------------------------|------------------------------------------------------------------------------------------------------------------------------------|----------|-----------------------------------------------------------|
| release                         | The namespaced name (namespace/name) of the Release custom resource initiating this pipeline execution                             | No       | -                                                         |
| releasePlan                     | The namespaced name (namespace/name) of the releasePlan                                                                            | No       | -                                                         |
| releasePlanAdmission            | The namespaced name (namespace/name) of the releasePlanAdmission                                                                   | No       | -                                                         |
| releaseServiceConfig            | The namespaced name (namespace/name) of the releaseServiceConfig                                                                   | No       | -                                                         |
| snapshot                        | The namespaced name (namespace/name) of the snapshot                                                                               | No       | -                                                         |
| enterpriseContractPolicy        | JSON representation of the EnterpriseContractPolicy                                                                                | No       | -                                                         |
| enterpriseContractExtraRuleData | Extra rule data to be merged into the policy specified in params.enterpriseContractPolicy. Use syntax "key1=value1,key2=value2..." | Yes      | pipeline_intention=release                                |
| taskGitUrl                      | The url to the git repo where the release-service-catalog tasks to be used are stored                                              | Yes      | https://github.com/konflux-ci/release-service-catalog.git |
| taskGitRevision                 | The revision in the taskGitUrl repo to be used                                                                                     | No       | -                                                         |
| ociStorage                      | The OCI repository where the Trusted Artifacts are stored                                                                          | Yes      | quay.io/konflux-ci/release-service-trusted-artifacts      |
| trustedArtifactsDebug           | Flag to enable debug logging in trusted artifacts. Set to a non-empty string to enable                                             | Yes      | ""                                                        |
| dataDir                         | The location where data will be stored                                                                                             | Yes      | /var/workdir/release                                      |
| orasOptions                     | Options passed to Trusted Artifact operations                                                                                      | Yes      | ""                                                        |
