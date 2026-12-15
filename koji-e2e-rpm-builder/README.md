# koji-e2e-rpm-2953 builder

Produces the **pinned RPM OCI artifact** for
`integration-tests/push-rpm-to-koji` on stone-stg (`PINNED_RPM_IMAGE`).

Output must include `cg_import.json`, RPM files, and the `koji.build-target`
annotation from the internal **import-to-quay** task in
`gitlab.cee.redhat.com/rhel-on-konflux/rpmbuild-pipeline`.

## Layout

| Path | Purpose |
|------|---------|
| `rpm-sources/` | Git repo contents: spec, patch, vendored `0.2.0.tar.gz`, `Dockerfile` |
| `.tekton/push.yaml` | PaC push PipelineRun (internal rpmbuild pipeline) |
| `konflux/` | Application, Component, manual PipelineRun template |
| `build.env` | Names, Quay image, `KOJI_TARGET` |
| `scripts/` | Tarball download, render manual PR, print pin exports |

## Prerequisites

- Cluster that resolves **gitlab.cee.redhat.com** and **pkgs.devel.redhat.com**
  (for example **kflux-rhel-p01**). stone-stg-rh01 does **not** today.
- For a **green stone-stg e2e**, Tekton Chains must sign the build on **stone-stg**
  (copying only the digest from another cluster is usually not enough for Conforma).
- Quay push to `quay.io/redhat-user-workloads-stage/dev-release-team-tenant/koji-e2e-rpm-2953`
  via `build-pipeline-koji-e2e-rpm-2953` (create Component first).
- `KOJI_TARGET` in `build.env` must match the scratch brew-stage target from the Koji team.

## Steps

### 1. Publish sources

Create a GitHub repo (for example `koji-e2e-rpm-2953-sources`) and push **`rpm-sources/`**
as the repository root (not the `koji-e2e-rpm-builder` folder).

```bash
cd rpm-sources
git init && git add . && git commit -m "Add osci-internal-test-package for koji e2e pin"
git remote add origin git@github.com:<org>/koji-e2e-rpm-2953-sources.git
git push -u origin main
```

### 2. Konflux Component (once)

In `dev-release-team-tenant`:

```bash
kubectl apply -f konflux/application.yaml
# Edit konflux/component.yaml: set source.git.url to your repo, then:
kubectl apply -f konflux/component.yaml
```

Wait for `build-pipeline-koji-e2e-rpm-2953` and PaC webhook / PR, or use a manual PipelineRun.

### 3. Build

**Option A — PaC:** Copy `.tekton/push.yaml` into the sources repo under `.tekton/`, merge PaC PR,
push to `main`.

**Option B — manual:**

```bash
export GIT_URL="https://github.com/<org>/koji-e2e-rpm-2953-sources"
export GIT_REVISION="<commit>"
./scripts/render-manual-pipelinerun.sh | kubectl apply -f -
```

Set `KOJI_TARGET` in `build.env` before rendering if it differs from `rhel-10.2-candidate`.

### 4. Pin for the catalog e2e

After `import-to-quay` succeeds and `chains.tekton.dev/signed=true`:

```bash
./scripts/pin-from-pipelinerun.sh dev-release-team-tenant <pipelinerun-name>
```

Paste the exports into `integration-tests/push-rpm-to-koji/test.env` or the e2e PipelineRun env.
Match `PINNED_KOJI_BUILD_TARGET` to the `koji.build-target` annotation on that digest.

## Vendored tarball

`rpm-sources/0.2.0.tar.gz` is included so the git tree is self-contained. The internal pipeline
still downloads lookaside from `pkgs.devel.redhat.com` unless you run a customized build. The
tarball helps future stone-stg builds that skip dist-git.

Regenerate:

```bash
./scripts/vendor-tarball.sh
```