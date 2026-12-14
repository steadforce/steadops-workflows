# Workflow tests

## Helm hydration

`.github/workflows/test-helm-hydration.yaml` renders the fixture charts with the
hydration workflow of this repository and compares the result against the
manifests in `golden/`.

The test calls the hydration workflow through
`uses: ./.github/workflows/helm-hydration.yaml`, which resolves to the version on
the pull request. A change to the workflow is therefore validated by the same run
that proposes it.

### Layout

| Path | Purpose |
|---|---|
| `fixtures/upstream/` | Stub charts the fixtures depend on via `file://`, so the tests need no chart repository |
| `fixtures/single-chart/` | One chart at the root of a `charts-root`, the one-chart-per-repository layout |
| `fixtures/monorepo/` | Three charts below a shared root |
| `golden/hydrated-<chart>-<environment>/` | Expected manifests, one directory per chart and environment in the artifacts the workflow publishes |

### What the fixtures cover

- Anchors and aliases in `helm-config.yaml`, including environments defined once
  and reused.
- An environment declaring `apis` and one that does not, which renders a
  capability-gated `ServiceMonitor` in the first case only.
- `primaryDependency`, for umbrella charts whose upstream chart is named
  differently from the chart itself.
- A CRD without ArgoCD annotations, and a CRD that already carries
  `sync-options`, which are the two paths through the annotation post-processing.
- Templates owned by the umbrella chart next to the templates of the upstream
  chart.
- Formatting `yq` would rewrite (`monorepo/service-a`: extra spaces after a key,
  a folded scalar with a more-indented line), which has to reach the golden as
  Helm renders it because only CRD files go through `yq`.
- A chart that does not commit `Chart.lock` and pins its dependency with a
  version range (`monorepo/service-c`), which is the layout of a repository that
  git-ignores the lock file. Its lock is git-ignored so the fixture keeps that
  shape.

### Pull request selection

`tests/select_pull_requests_test.sh` runs the "Select pull requests" step of the
workflow, taken from it with `yq`, against a scratch environment branch and a
fake `gh`, since render-only mode never reaches that step. It covers a render
compared with an open pull request and with the environment branch, and an
open pull request whose base moved: kept when the move left its manifest
directory alone, and then still compared with the render, refreshed when it changed that directory, when the branch
carries a commit of its own, or when its fork point lies beyond the fetch
depth. `test-helm-hydration.yaml` runs it as the job `select-pull-requests`.

### Pull request description

`tests/describe_change_test.sh` runs the "Describe the change" step the same
way, against environment branches whose last hydration commit was merged as
is, squashed (GitHub then appends `Co-authored-by` after a blank line, which
takes `Hydrated-From` out of git's trailers) and written without trailers. The
job `select-pull-requests` runs it as well.

### Updating the goldens

```bash
tests/regenerate-golden.sh
```

Review the diff before committing it. Helm renders trailing whitespace
differently between releases, so the goldens are only valid for the Helm version
pinned in the script, in `test-helm-hydration.yaml` and in
`validate-renovate-rollout.yaml`. Renovate updates the three in one pull request;
when the new version renders differently, its checks fail until the goldens are
regenerated on its branch.
