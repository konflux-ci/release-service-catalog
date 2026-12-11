# Rebuild the pinned disk

Rebuild this disk only when the digest in `test.env` can no longer be pulled, or when the disk
contents must change. Run it once on `stone-stg-rh01`. Tekton Chains on that cluster signs the
image with the key this suite's Enterprise Contract policy trusts.

The source is public centos-bootc. This build does not need a `registry.redhat.com` pull secret
or a subscription activation key.

## bib.yaml

Commit this file in a public git repository. The clone url and the commit you build are the git
identity Chains writes into the signature.

```yaml
---
bootc-builder-image: "quay.io/centos-bootc/bootc-image-builder:latest"
source-image: "quay.io/centos-bootc/centos-bootc:stream9"
```

## PipelineRun

Create a PipelineRun in `dev-release-team-tenant`. A Pipeline object cannot be created in that
namespace, so put the pipeline in `pipelineSpec`.

The PipelineRun service account must be able to push the output image. Use the build service
account of the Component that owns that repository. Konflux names it `build-pipeline-` plus the
Component name. In `dev-release-team-tenant`, find the Component whose `spec.containerImage` is
the repository in `pinned_disk_image`, and use that account.

If that Component has been deleted, create a new one in `dev-release-team-tenant` with
`spec.containerImage` set to the repository you will push. Konflux creates its ImageRepository
and its build service account. Wait until the account exists, then use it. A GitHub user cannot
push the image.

Give the output image a new tag. The e2e later pins the digest, without the tag.

Schedule the pod on the tenant workers:

```yaml
nodeSelector:
  konflux-ci.dev/workload: konflux-tenants
tolerations:
  - effect: NoSchedule
    key: konflux-ci.dev/workload
    operator: Equal
    value: konflux-tenants
```

Set the pipeline timeout to at least 3 hours. Three tasks:

1. `git-clone-oci-ta` from
   `quay.io/konflux-ci/tekton-catalog/task-git-clone-oci-ta:0.1@sha256:2c388d28651457db60bb90287e7d8c3680303197196e4476878d98d81e8b6dc9`.
   Clone the repository that contains `bib.yaml`. Leave the `basic-auth` workspace unbound. An
   empty auth directory makes the clone fail. Store the clone as
   `$(params.output-image).git`.
2. `build-vm-image` from
   `quay.io/konflux-ci/tekton-catalog/task-build-vm-image:0.3@sha256:1f7d3c06136198f901b108a41500cd026a842138e8754bff87fee9b741e3669d`.

Pass these task parameters:

| Parameter | Value |
| --- | --- |
| `PLATFORM` | `linux-root/amd64` |
| `OUTPUT_IMAGE` | the Quay image and tag above |
| `SOURCE_ARTIFACT` | the clone task result |
| `IMAGE_TYPE` | `vhd` |
| `BIB_CONFIG_FILE` | path of `bib.yaml` in the cloned repository |

Leave `SKIP_SBOM_GENERATION` unset. The default is `"false"`. Leave `SBOM_TYPE` at `spdx`. The
task downloads the SBOM from `quay.io/centos-bootc/centos-bootc:stream9` and attaches it to the
disk. That SBOM contains the base-image data. If the download fails, the task writes a placeholder
with no base-image data, and Conforma rejects the disk.

3. A Clair, TPA, or roxctl task that succeeds, in this same PipelineRun, after the disk is pushed.
   `build-vm-image` does not scan. Chains records the scan result in the SLSA provenance.
   `cve.cve_results_found` fails when that result is missing.

`IMAGE_TYPE=vhd` writes `/output/vpc/disk.vhd`, compresses it to `disk.vhd.gz`, and pushes that
file as an OCI artifact (`application/vnd.diskimage.vhd.gzip`).

The suite policy keeps `@minimal` and excludes `base_image_registries.base_image_permitted` and
`cve.cve_blockers`. `quay.io/centos/centos` is not an rh-release base image, and the centos-bootc
scan reports high and critical CVEs. Unpatched CVEs with no fix stay warnings and do not fail the
release.

Also set a pipeline parameter named `build-platforms` to `["linux-root/amd64"]`. Kueue rejects
the disk TaskRun unless the PipelineRun lists that architecture. `linux/amd64` is the wrong
host: that user has no passwordless sudo, and the build exits immediately.

On `stone-stg-rh01`, the `linux-root/amd64` host allows passwordless sudo only for
`/usr/bin/podman`. The task also runs `sudo rm /usr/share/containers/mounts.conf` before
`podman`. Stage refuses that `rm` and asks for a password, so the remote script exits 1. For a
stage rebuild, change that first command to
`sudo -n rm -f /usr/share/containers/mounts.conf || true` and leave the `sudo podman` commands
as they are. Copy the task into `pipelineSpec` to make that change. `stepSpecs` cannot change
the script.

## After the run succeeds

Read these results from the PipelineRun:

- `IMAGE_REFERENCE`
- `CHAINS-GIT_URL`
- `CHAINS-GIT_COMMIT`

Confirm `chains.tekton.dev/signed=true` on the disk TaskRun.

In `test.env`, set `pinned_disk_image` to the repository plus `@sha256:...`, with the tag
removed. Set `pinned_disk_git_url` and `pinned_disk_git_revision` to the two Chains results.
In `resources/managed/ec-policy.yaml`, set `allowed_target_branch_patterns` to the branch that
contains that commit. The mapping source stays `disk.vhd.gz`.
