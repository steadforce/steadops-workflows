#!/usr/bin/env bash
# Unit tests of the labeller's helpers, its render against the hydration goldens, the workflow revision lookup and the release preflight.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
temporary="$(mktemp -d "$root/.rollout-test.XXXXXX")"
trap 'rm -rf "$temporary"' EXIT
export GITHUB_REPOSITORY=example/platform
source "$root/scripts/label-renovate-hydration.sh"
work="$temporary/work"
mkdir -p "$work"

(
    api_list() { printf '%s\n' '[{"filename":"hydrated-manifests/demo/config.yaml","previous_filename":"hydrated-manifests/other/config.yaml"},{"filename":"hydrated-manifests/demo/values.yaml"}]'; }
    [[ "$(pull_files 1)" == $'hydrated-manifests/demo/config.yaml\nhydrated-manifests/demo/values.yaml\nhydrated-manifests/other/config.yaml' ]]
    api_list() { jq -n '[range(3000) | {filename: "Chart.yaml"}]'; }
    if pull_files 1 > /dev/null 2>&1; then exit 1; fi
)
echo 'Renamed files include both source and destination paths in scope checks'

# Discovery mirrors `find charts-root -maxdepth depth -name helm-config.yaml` of helm-hydration.yaml.
mkdir -p "$temporary/discovery" && cd "$temporary/discovery"
git init --quiet -b main
mkdir -p infrastructure/demo infrastructure/other/nested apps/web
touch helm-config.yaml infrastructure/demo/helm-config.yaml infrastructure/other/nested/helm-config.yaml apps/web/helm-config.yaml
git add . && git -c user.name=test -c user.email=test@example.invalid commit --quiet -m discovery
CHARTS_ROOT=. DISCOVERY_DEPTH=1
[[ "$(charts_at HEAD)" == . ]]
if multi_chart_at HEAD; then exit 1; fi
CHARTS_ROOT=. DISCOVERY_DEPTH=3
[[ "$(charts_at HEAD | sort | paste -sd' ')" == ". apps/web infrastructure/demo" ]]
multi_chart_at HEAD
CHARTS_ROOT=./infrastructure/ DISCOVERY_DEPTH=2
[[ "$(charts_at HEAD)" == infrastructure/demo ]]
CHARTS_ROOT=infrastructure DISCOVERY_DEPTH=3
[[ "$(charts_at HEAD | sort | paste -sd' ')" == "infrastructure/demo infrastructure/other/nested" ]]
echo 'Discovery matches helm-hydration.yaml for root, nested and multi-chart layouts'

# Eligibility: the Renovate author, an eligible update label, no major, one discovered chart's Chart.yaml and Chart.lock only.
CHARTS_ROOT=. DISCOVERY_DEPTH=3
candidate='{"number":1,"user":{"login":"renovate[bot]"},"labels":[{"name":"renovate"},{"name":"update:minor"}]}'
pull_files() { printf '%s\n' infrastructure/demo/Chart.yaml infrastructure/demo/Chart.lock; }
[[ "$(renovate_chart_dir "$candidate" HEAD)" == infrastructure/demo ]]
[[ "$(renovate_chart_dir "$(jq '.labels |= map(select(.name != "renovate"))' <<< "$candidate")" HEAD)" == infrastructure/demo ]]
ELIGIBLE_UPDATE_LABELS='["update:patch"]'
if renovate_chart_dir "$candidate" HEAD 2> /dev/null; then exit 1; fi
[[ "$(renovate_chart_dir "$(jq '.labels = [{name:"update:patch"}]' <<< "$candidate")" HEAD)" == infrastructure/demo ]]
ELIGIBLE_UPDATE_LABELS='["update:patch","update:minor"]'
if renovate_chart_dir "$(jq '.user.login = "someone"' <<< "$candidate")" HEAD 2> /dev/null; then exit 1; fi
if renovate_chart_dir "$(jq '.labels += [{name:"update:major"}]' <<< "$candidate")" HEAD 2> /dev/null; then exit 1; fi
if renovate_chart_dir "$(jq '.labels = []' <<< "$candidate")" HEAD 2> /dev/null; then exit 1; fi
pull_files() { printf '%s\n' infrastructure/demo/Chart.yaml infrastructure/other/Chart.lock; }
if renovate_chart_dir "$candidate" HEAD 2> /dev/null; then exit 1; fi
pull_files() { printf '%s\n' infrastructure/demo/Chart.yaml infrastructure/demo/values.yaml; }
if renovate_chart_dir "$candidate" HEAD 2> /dev/null; then exit 1; fi
pull_files() { printf '%s\n' charts/shared/Chart.yaml; }
[[ "$(renovate_chart_dir "$candidate" HEAD 2>&1 >/dev/null)" == *'is not a chart the hydration discovers'* ]]
pull_files() { printf '%s\n' Chart.yaml Chart.lock; }
[[ "$(renovate_chart_dir "$candidate" HEAD)" == . ]]
echo 'Eligibility checks the author, the update labels and the changed files'

# Values files count only when enabled, and only the chart's own; a manual label outweighs an eligible one.
(
    VALUES_UPDATES=true
    pull_files() { printf '%s\n' infrastructure/demo/values.yaml; }
    [[ "$(renovate_chart_dir "$candidate" HEAD)" == infrastructure/demo ]]
    pull_files() { printf '%s\n' infrastructure/demo/Chart.yaml infrastructure/demo/values-subchart-overrides.yaml infrastructure/demo/values-dev.yml; }
    [[ "$(renovate_chart_dir "$candidate" HEAD)" == infrastructure/demo ]]
    pull_files() { printf '%s\n' infrastructure/demo/values.yaml infrastructure/other/values.yaml; }
    if renovate_chart_dir "$candidate" HEAD 2> /dev/null; then exit 1; fi
    pull_files() { printf '%s\n' infrastructure/demo/values.yaml infrastructure/demo/templates/deployment.yaml; }
    [[ "$(renovate_chart_dir "$candidate" HEAD 2>&1 >/dev/null)" == *'files other than its Chart.yaml, Chart.lock and values files'* ]]
    pull_files() { printf '%s\n' infrastructure/demo/config/values.yaml; }
    if renovate_chart_dir "$candidate" HEAD 2> /dev/null; then exit 1; fi
    VALUES_UPDATES=false
    pull_files() { printf '%s\n' infrastructure/demo/values.yaml; }
    if renovate_chart_dir "$candidate" HEAD 2> /dev/null; then exit 1; fi
    pull_files() { printf '%s\n' infrastructure/demo/Chart.yaml infrastructure/demo/Chart.lock; }
    MANUAL_UPDATE_LABELS='["update:manual"]'
    [[ "$(renovate_chart_dir "$candidate" HEAD)" == infrastructure/demo ]]
    [[ "$(renovate_chart_dir "$(jq '.labels += [{name:"update:manual"}]' <<< "$candidate")" HEAD 2>&1 >/dev/null)" == *'it carries `update:manual`, which keeps it with a person'* ]]
    [[ "$(renovate_chart_dir "$(jq '.labels += [{name:"update:major"}]' <<< "$candidate")" HEAD 2>&1 >/dev/null)" == *'it carries `update:major`'* ]]
    [[ "$(renovate_chart_dir "$(jq '.labels = [{name:"update:digest"}]' <<< "$candidate")" HEAD 2>&1 >/dev/null)" == *'its update type is not one of update:patch, update:minor'* ]]
)
echo 'Eligibility takes values files only with values-updates, and manual labels outweigh eligible ones'

# The inputs are checked before anything else runs, so a misconfigured caller fails instead of labelling by surprise.
(
    sha="$(printf '%040d' 0)" output=""
    MANUAL_UPDATE_LABELS='"update:manual"'
    output="$(main "$sha" 2>&1)" && exit 1
    [[ "$output" == *'manual-update-labels must be a JSON array of labels that are not eligible'* ]]
    MANUAL_UPDATE_LABELS='["update:minor"]'
    output="$(main "$sha" 2>&1)" && exit 1
    [[ "$output" == *'manual-update-labels must be a JSON array of labels that are not eligible'* ]]
    MANUAL_UPDATE_LABELS='["update:manual"]' VALUES_UPDATES=yes
    output="$(main "$sha" 2>&1)" && exit 1
    [[ "$output" == *'values-updates must be true or false'* ]]
    VALUES_UPDATES=false IGNORED_POD_ANNOTATIONS='"rollme"'
    output="$(main "$sha" 2>&1)" && exit 1
    [[ "$output" == *'ignored-pod-annotations must be a JSON array of annotation names'* ]]
    IGNORED_POD_ANNOTATIONS='[""]'
    output="$(main "$sha" 2>&1)" && exit 1
    [[ "$output" == *'ignored-pod-annotations must be a JSON array of annotation names'* ]]
)
echo 'Manual labels that are no array or overlap the eligible ones, a values-updates that is no boolean and ignored annotations that are no names stop the run'

(
    pull_files() {
        if [[ -n "${2:-}" ]]; then printf '%s\n' infrastructure/demo/Chart.yaml;
        else printf '%s\n' infrastructure/demo/Chart.yaml infrastructure/demo/values.yaml; fi
    }
    if renovate_chart_dir "$candidate" HEAD 2> /dev/null; then exit 1; fi
    pull_files() {
        if [[ -n "${2:-}" ]]; then printf '%s\n' infrastructure/demo/Chart.yaml infrastructure/demo/values.yaml;
        else printf '%s\n' infrastructure/demo/Chart.yaml; fi
    }
    if renovate_chart_dir "$candidate" HEAD 2> /dev/null; then exit 1; fi
)
echo 'Eligibility checks the entire source PR as well as its integrated commit delta'

# A root chart update like istio-cni's includes both the old and new vendored archive.
(
    mkdir -p "$temporary/archive-chart/charts" "$temporary/package/cni"
    cd "$temporary/archive-chart"
    git init --quiet -b main
    touch helm-config.yaml
    package() {
        printf 'apiVersion: v2\nname: cni\nversion: %s\n' "$1" > "$temporary/package/cni/Chart.yaml"
        helm package "$temporary/package/cni" --destination charts > /dev/null
    }
    chart_files() {
        printf 'apiVersion: v2\nname: istio-cni\nversion: 0.0.0\ndependencies:\n- name: cni\n  version: %s\n  repository: https://example.invalid\n' "$1" > Chart.yaml
        printf 'dependencies:\n- name: cni\n  version: %s\n  repository: https://example.invalid\n' "$1" > Chart.lock
    }
    package 1.30.7
    chart_files 1.30.7
    git add . && git -c user.name=test -c user.email=test@example.invalid commit --quiet -m old
    base="$(git rev-parse HEAD)"
    rm charts/cni-1.30.7.tgz
    package 1.30.8
    chart_files 1.30.8
    git add -A
    make_update() {
        git add -A
        printf 'update\n' | git -c user.name=test -c user.email=test@example.invalid commit-tree "$(git write-tree)" -p "$base"
    }
    update="$(make_update)"
    pull_files() { git diff --no-renames --name-only "$base" "$update"; }
    CHARTS_ROOT=. DISCOVERY_DEPTH=1
    [[ "$(renovate_chart_dir "$candidate" "$update")" == . ]]

    cp charts/cni-1.30.8.tgz "$temporary/good-cni.tgz"
    printf 'not an archive\n' > charts/cni-1.30.8.tgz
    update="$(make_update)"
    if renovate_chart_dir "$candidate" "$update" 2> /dev/null; then exit 1; fi

    printf 'apiVersion: v2\nname: cni\nversion: 1.30.9\n' > "$temporary/package/cni/Chart.yaml"
    tar -czf charts/cni-1.30.8.tgz -C "$temporary/package" cni/Chart.yaml
    update="$(make_update)"
    if renovate_chart_dir "$candidate" "$update" 2> /dev/null; then exit 1; fi

    printf 'apiVersion: v2\nname: cni\nversion: 1.30.8\n' > "$temporary/package/cni/Chart.yaml"
    tar -czf charts/cni-1.30.8.tgz -C "$temporary/package" cni/Chart.yaml cni/Chart.yaml
    update="$(make_update)"
    if renovate_chart_dir "$candidate" "$update" 2> /dev/null; then exit 1; fi

    ln -s Chart.yaml "$temporary/package/cni/link"
    tar -czf charts/cni-1.30.8.tgz -C "$temporary/package" cni/Chart.yaml cni/link
    update="$(make_update)"
    if renovate_chart_dir "$candidate" "$update" 2> /dev/null; then exit 1; fi
    rm "$temporary/package/cni/link"

    printf 'apiVersion: v2\nname: other\nversion: 1.30.8\n' > "$temporary/package/cni/Chart.yaml"
    tar -czf charts/cni-1.30.8.tgz -C "$temporary/package" cni/Chart.yaml
    update="$(make_update)"
    if renovate_chart_dir "$candidate" "$update" 2> /dev/null; then exit 1; fi

    cp "$temporary/good-cni.tgz" charts/cni-1.30.8.tgz
    printf '%s\n' '- name: cni' '  version: 1.30.9' '  repository: https://example.invalid' >> Chart.lock
    update="$(make_update)"
    if renovate_chart_dir "$candidate" "$update" 2> /dev/null; then exit 1; fi

    chart_files 1.30.8
    cp "$temporary/good-cni.tgz" charts/unrelated-1.30.8.tgz
    update="$(make_update)"
    if renovate_chart_dir "$candidate" "$update" 2> /dev/null; then exit 1; fi
    rm charts/unrelated-1.30.8.tgz
    update="$(make_update)"
    pull_files() { printf '%s\n' Chart.lock charts/cni-1.30.7.tgz charts/cni-1.30.8.tgz; }
    if renovate_chart_dir "$candidate" "$update" 2> /dev/null; then exit 1; fi
    pull_files() { printf '%s\n' Chart.yaml Chart.lock charts/cni-1.30.7.tgz charts/cni-1.30.8.tgz templates/extra.yaml; }
    if renovate_chart_dir "$candidate" "$update" 2> /dev/null; then exit 1; fi

    chart_files 1.30.7
    update="$(make_update)"
    pull_files() { git diff --no-renames --name-only "$base" "$update"; }
    if renovate_chart_dir "$candidate" "$update" 2> /dev/null; then exit 1; fi
    if dependency_archive "$update" . charts/cni-1.30.7.tgz 2> /dev/null; then exit 1; fi
    chart_files 1.30.8
    rm charts/cni-1.30.8.tgz
    ln -s "$temporary/good-cni.tgz" charts/cni-1.30.8.tgz
    update="$(make_update)"
    pull_files() { git diff --no-renames --name-only "$base" "$update"; }
    if renovate_chart_dir "$candidate" "$update" 2> /dev/null; then exit 1; fi

    git show "$base:charts/cni-1.30.7.tgz" > "$temporary/old-cni.tgz"
    mkdir -p "$temporary/nested-archive/apps/demo/charts"
    cd "$temporary/nested-archive"
    git init --quiet -b main
    (cd apps/demo && touch helm-config.yaml && chart_files 1.30.7)
    cp "$temporary/old-cni.tgz" apps/demo/charts/cni-1.30.7.tgz
    git add . && git -c user.name=test -c user.email=test@example.invalid commit --quiet -m old
    base="$(git rev-parse HEAD)"
    (cd apps/demo && chart_files 1.30.8)
    rm apps/demo/charts/cni-1.30.7.tgz
    cp "$temporary/good-cni.tgz" apps/demo/charts/cni-1.30.8.tgz
    update="$(make_update)"
    CHARTS_ROOT=apps DISCOVERY_DEPTH=2
    [[ "$(renovate_chart_dir "$candidate" "$update")" == apps/demo ]]
)
echo 'Vendored archives match unique changed lock entries and valid chart metadata'

# What a render reads: the chart, its file:// dependencies recursively and its value files, wherever they are.
cat > infrastructure/demo/Chart.yaml <<'EOF'
apiVersion: v2
name: demo
version: 1.0.0
dependencies:
- name: shared
  version: 1.0.0
  repository: file://../../charts/shared
- name: upstream
  version: 2.0.0
  repository: https://charts.example.invalid
EOF
mkdir -p charts/shared charts/base
printf 'apiVersion: v2\nname: shared\nversion: 1.0.0\ndependencies:\n- name: base\n  version: 1.0.0\n  repository: file://../base\n' > charts/shared/Chart.yaml
printf 'apiVersion: v2\nname: base\nversion: 1.0.0\n' > charts/base/Chart.yaml
printf 'environments:\n  dev: &environment\n    valueFiles: [values.yaml, ../common.yaml]\n  prod: *environment\n' > infrastructure/demo/helm-config.yaml
git add . && git -c user.name=test -c user.email=test@example.invalid commit --quiet -m inputs
[[ "$(render_inputs HEAD infrastructure/demo | LC_ALL=C sort -u | paste -sd' ')" == "charts/base charts/shared infrastructure/common.yaml infrastructure/demo infrastructure/demo/values.yaml" ]]
key="$(input_key HEAD infrastructure/demo)"
[[ "$key" =~ ^[0-9a-f]{64}$ ]]
touch apps/web/values.yaml && git add . && git -c user.name=test -c user.email=test@example.invalid commit --quiet -m elsewhere
[[ "$(input_key HEAD infrastructure/demo)" == "$key" ]]
printf 'replicas: 2\n' > charts/base/values.yaml && git add . && git -c user.name=test -c user.email=test@example.invalid commit --quiet -m nested
[[ "$(input_key HEAD infrastructure/demo)" != "$key" ]]
printf 'apiVersion: v2\nname: demo\nversion: 1.0.0\ndependencies:\n- name: outside\n  version: 1.0.0\n  repository: file://../../../outside\n' > infrastructure/demo/Chart.yaml
git add . && git -c user.name=test -c user.email=test@example.invalid commit --quiet -m outside
[[ -z "$(input_key HEAD infrastructure/demo)" ]]
echo 'Render inputs follow file:// dependencies recursively; their key ignores changes elsewhere and gives up outside the repository'

# A symlink on or below an input leaves no key: its blob does not change with its target, and resolving it in the checkout would read another commit.
mkdir -p "$temporary/symlinks" && cd "$temporary/symlinks"
git init --quiet -b main
mkdir -p infrastructure/demo shared
printf 'apiVersion: v2\nname: demo\nversion: 1.0.0\n' > infrastructure/demo/Chart.yaml
printf 'environments:\n  dev:\n    valueFiles: [values.yaml, ../../shared/link.yaml]\n' > infrastructure/demo/helm-config.yaml
printf 'setting: plain\n' > infrastructure/demo/values.yaml
printf 'setting: shared\n' > shared/values.yaml
git add . && git -c user.name=test -c user.email=test@example.invalid commit --quiet -m plain
[[ -n "$(input_key HEAD infrastructure/demo)" ]]
ln -s values.yaml shared/link.yaml
git add . && git -c user.name=test -c user.email=test@example.invalid commit --quiet -m 'symlinked value file'
[[ -z "$(input_key HEAD infrastructure/demo)" ]]
rm shared/link.yaml
ln -s ../../shared/values.yaml infrastructure/demo/values.yaml.link
git add -A && git -c user.name=test -c user.email=test@example.invalid commit --quiet -m 'symlink inside the chart'
[[ -z "$(input_key HEAD infrastructure/demo)" ]]
[[ -n "$(input_key HEAD~2 infrastructure/demo)" ]]
echo 'A symlink on or below a render input disables the shared render cache for that commit'

# apiVersion v1 charts list their dependencies in requirements.yaml, which Helm 3 still reads; a key blind to them reuses stale renders.
mkdir -p "$temporary/requirements" && cd "$temporary/requirements"
git init --quiet -b main
mkdir -p infrastructure/legacy charts/old charts/older
printf 'apiVersion: v1\nname: legacy\nversion: 1.0.0\n' > infrastructure/legacy/Chart.yaml
printf 'dependencies:\n- name: old\n  version: 1.0.0\n  repository: file://../../charts/old\n' > infrastructure/legacy/requirements.yaml
printf 'environments:\n  dev: {}\n' > infrastructure/legacy/helm-config.yaml
printf 'apiVersion: v1\nname: old\nversion: 1.0.0\n' > charts/old/Chart.yaml
printf 'dependencies:\n- name: older\n  version: 1.0.0\n  repository: file://../older\n' > charts/old/requirements.yaml
printf 'apiVersion: v1\nname: older\nversion: 1.0.0\n' > charts/older/Chart.yaml
git add . && git -c user.name=test -c user.email=test@example.invalid commit --quiet -m legacy
[[ "$(render_inputs HEAD infrastructure/legacy | LC_ALL=C sort -u | paste -sd' ')" == "charts/old charts/older infrastructure/legacy" ]]
key="$(input_key HEAD infrastructure/legacy)"
printf 'replicas: 2\n' > charts/older/values.yaml
git add . && git -c user.name=test -c user.email=test@example.invalid commit --quiet -m 'change a requirements.yaml dependency'
[[ -n "$key" && "$(input_key HEAD infrastructure/legacy)" != "$key" ]]
echo 'Render inputs follow file:// dependencies listed in requirements.yaml as well'

# Helm reads file:///... as an absolute path, which no commit records; it is found through dependencies and leaves no render key.
mkdir -p "$temporary/absolute" && cd "$temporary/absolute"
git init --quiet -b main
mkdir -p infrastructure/demo charts/shared
printf 'apiVersion: v2\nname: demo\nversion: 1.0.0\ndependencies:\n- name: shared\n  version: 1.0.0\n  repository: file://../../charts/shared\n' > infrastructure/demo/Chart.yaml
printf 'environments:\n  dev: {}\n' > infrastructure/demo/helm-config.yaml
printf 'apiVersion: v2\nname: shared\nversion: 1.0.0\n' > charts/shared/Chart.yaml
git add . && git -c user.name=test -c user.email=test@example.invalid commit --quiet -m relative
[[ -z "$(unrecorded_input HEAD infrastructure/demo)" ]]
renderable HEAD infrastructure/demo
[[ -n "$(input_key HEAD infrastructure/demo)" ]]
printf 'dependencies:\n- name: outside\n  version: 1.0.0\n  repository: file:///opt/charts/outside\n' > charts/shared/requirements.yaml
git add . && git -c user.name=test -c user.email=test@example.invalid commit --quiet -m absolute
[[ "$(unrecorded_input HEAD infrastructure/demo)" == $'file:///opt/charts/outside\tan absolute path' ]]
if renderable HEAD infrastructure/demo; then exit 1; fi
[[ "$HOLDS_REASON" == *'`file:///opt/charts/outside`'* ]]
[[ -z "$(input_key HEAD infrastructure/demo)" ]]
renderable HEAD~1 infrastructure/demo
echo 'An absolute file:// dependency, also two charts down, makes a commit unrenderable and leaves no render key'

# Relative paths that lead out of the repository read today's content just the same, as a dependency or as a value file.
printf 'dependencies:\n- name: outside\n  version: 1.0.0\n  repository: file://../../../outside\n' > charts/shared/requirements.yaml
git add . && git -c user.name=test -c user.email=test@example.invalid commit --quiet -m 'relative outside'
[[ "$(unrecorded_input HEAD infrastructure/demo)" == $'file://../../../outside\ta path outside the repository' ]]
if renderable HEAD infrastructure/demo; then exit 1; fi
[[ "$HOLDS_REASON" == *'`file://../../../outside` at '*', a path outside the repository, '* ]]
git rm --quiet charts/shared/requirements.yaml
printf 'environments:\n  dev:\n    valueFiles: [values.yaml, ../../../values.yaml]\n' > infrastructure/demo/helm-config.yaml
git add . && git -c user.name=test -c user.email=test@example.invalid commit --quiet -m 'value file outside'
[[ "$(unrecorded_input HEAD infrastructure/demo)" == $'../../../values.yaml\ta value file outside the repository' ]]
if renderable HEAD infrastructure/demo; then exit 1; fi
[[ -z "$(input_key HEAD infrastructure/demo)" ]]
echo 'A file:// dependency or value file outside the repository makes a commit unrenderable as well'

# A .. after a symlink leads to its target's parent; resolved as text it would hash a file Helm never reads.
mkdir -p "$temporary/dotdot" && cd "$temporary/dotdot"
git init --quiet -b main
mkdir -p infrastructure/demo infrastructure/link elsewhere/dir
printf 'apiVersion: v2\nname: demo\nversion: 1.0.0\n' > infrastructure/demo/Chart.yaml
printf 'environments:\n  dev:\n    valueFiles: [../link/../values.yaml]\n' > infrastructure/demo/helm-config.yaml
touch infrastructure/link/.keep infrastructure/values.yaml elsewhere/values.yaml
git add . && git -c user.name=test -c user.email=test@example.invalid commit --quiet -m 'real directory'
[[ "$(resolve_path HEAD infrastructure/demo ../link/../values.yaml)" == infrastructure/values.yaml ]]
[[ "$(resolve_path HEAD . infrastructure/demo/../demo)" == infrastructure/demo ]]
status=0
resolve_path HEAD infrastructure/demo ../../../outside > /dev/null || status=$?
[[ "$status" -eq 3 ]]
[[ -n "$(input_key HEAD infrastructure/demo)" ]]
git rm --quiet -r infrastructure/link
ln -s ../elsewhere/dir infrastructure/link
git add . && git -c user.name=test -c user.email=test@example.invalid commit --quiet -m 'symlinked directory'
status=0
resolve_path HEAD infrastructure/demo ../link/../values.yaml > /dev/null || status=$?
[[ "$status" -eq 1 ]]
[[ -z "$(input_key HEAD infrastructure/demo)" ]]
# A symlink inside the commit only costs the cache; the commit stays renderable.
renderable HEAD infrastructure/demo
echo 'Paths resolve one component at a time against the commit, so a symlink hidden behind .. leaves no key'

# Canonical comparison ignores key order and formatting, not content.
mkdir -p "$temporary/first" "$temporary/second"
printf 'kind: ConfigMap\napiVersion: v1\nmetadata: {name: demo}\ndata: {version: old}\n' > "$temporary/first/config.yaml"
printf 'apiVersion: v1\nkind: ConfigMap\ndata: {version: old}\nmetadata: {name: demo}\n' > "$temporary/second/config.yaml"
[[ "$(canonical "$temporary/first")" == "$(canonical "$temporary/second")" ]]
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: demo}\ndata: {version: new}\n' > "$temporary/second/config.yaml"
[[ "$(canonical "$temporary/first")" != "$(canonical "$temporary/second")" ]]
canonical "$temporary/first" > "$temporary/first.canonical"
canonical "$temporary/second" > "$temporary/second.canonical"
[[ "$(differing_files "$temporary/first.canonical" "$temporary/second.canonical")" == '`config.yaml`' ]]
[[ -z "$(canonical "$temporary/nonexistent")" ]]
printf 'not: [valid\n' > "$temporary/second/config.yaml"
if canonical "$temporary/second" > /dev/null 2>&1; then exit 1; fi
echo 'Canonical comparison ignores formatting and names the files that differ'

# A random pod template annotation is dropped only when named, only from pod templates, and only that key.
(
    mkdir -p "$temporary/random/first" "$temporary/random/second"
    deployment='apiVersion: apps/v1\nkind: Deployment\nmetadata: {name: demo, annotations: {rollme: %s}}\nspec:\n  template:\n    metadata: {annotations: {rollme: %s, keep: same}}\n'
    cronjob='---\napiVersion: batch/v1\nkind: CronJob\nmetadata: {name: demo}\nspec: {jobTemplate: {spec: {template: {metadata: {annotations: {rollme: %s}}}}}}\n'
    printf "$deployment$cronjob" top abc abc > "$temporary/random/first/workload.yaml"
    printf "$deployment$cronjob" top xyz xyz > "$temporary/random/second/workload.yaml"
    [[ "$(canonical "$temporary/random/first")" != "$(canonical "$temporary/random/second")" ]]
    IGNORED_POD_ANNOTATIONS='["rollme"]'
    [[ "$(canonical "$temporary/random/first")" == "$(canonical "$temporary/random/second")" ]]
    [[ "$(canonical "$temporary/random/first")" == *'"keep":"same"'* ]]
    printf "$deployment$cronjob" other xyz xyz > "$temporary/random/second/workload.yaml"
    [[ "$(canonical "$temporary/random/first")" != "$(canonical "$temporary/random/second")" ]]
    printf 'kind: ConfigMap\napiVersion: v1\nmetadata: {name: demo}\n' > "$temporary/random/first/config.yaml"
    IGNORED_POD_ANNOTATIONS='[]'
    without="$(canonical "$temporary/random/first")"
    IGNORED_POD_ANNOTATIONS='["unused"]'
    [[ "$(canonical "$temporary/random/first")" == "$without" ]]
)
echo 'Ignored pod annotations leave out a random rollme from pod templates and nothing else'

# A file name with a newline cannot fake the boundary to another file and so stand in for a deleted manifest.
mkdir -p "$temporary/names/render" "$temporary/names/crafted"
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: a}\n' > "$temporary/names/render/a.yaml"
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: b}\n' > "$temporary/names/render/b.yaml"
cp "$temporary/names/render/b.yaml" "$temporary/names/crafted/a.yaml
$(yq -o=json -I=0 'sort_keys(..)' "$temporary/names/render/a.yaml")
== b.yaml"
[[ "$(canonical "$temporary/names/render")" != "$(canonical "$temporary/names/crafted")" ]]
canonical "$temporary/names/render" > "$temporary/names/render.canonical"
canonical "$temporary/names/crafted" > "$temporary/names/crafted.canonical"
[[ "$(differing_files "$temporary/names/render.canonical" "$temporary/names/crafted.canonical")" == *'\n'* ]]
echo 'File names are encoded, so a newline in one cannot stand in for a deleted manifest'

printf '{"kind":"ConfigMap","apiVersion":"v1","metadata":{"name":"extra"}}\n' > "$temporary/first/extra.json"
canonical "$temporary/first" > "$temporary/json-before.canonical"
grep -qxF '== "extra.json"' "$temporary/json-before.canonical"
printf '{"kind":"ConfigMap","apiVersion":"v1","metadata":{"name":"changed"}}\n' > "$temporary/first/extra.json"
canonical "$temporary/first" > "$temporary/json-after.canonical"
if cmp -s "$temporary/json-before.canonical" "$temporary/json-after.canonical"; then exit 1; fi
printf 'extra.yaml export-ignore\n' > "$temporary/first/.gitattributes"
printf 'unverified content\n' > "$temporary/first/resource.txt"
canonical "$temporary/first" > "$temporary/all-files.canonical"
grep -qxF '== ".gitattributes"' "$temporary/all-files.canonical"
grep -qxF '== "resource.txt"' "$temporary/all-files.canonical"
echo 'Canonical comparison includes JSON, attributes and unsupported file extensions'

(
    mkdir -p "$temporary/cache-check" && cd "$temporary/cache-check"
    git init --quiet -b main
    for chart_dir in apps/api apps-api; do
        mkdir -p "$chart_dir"
        printf 'environments:\n  dev: {}\n' > "$chart_dir/helm-config.yaml"
    done
    mkdir -p hydrated-manifests/apps/api hydrated-manifests/apps-api
    printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: hidden}\n' > hydrated-manifests/apps/api/hidden.yaml
    printf 'hidden.yaml export-ignore\n' > hydrated-manifests/apps/api/.gitattributes
    printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: other}\n' > hydrated-manifests/apps-api/other.yaml
    git add . && git -c user.name=test -c user.email=test@example.invalid commit --quiet -m caches
    render_tree() {
        mkdir -p "$3"
        printf 'apiVersion: v1\nkind: ConfigMap\ndata: {chart: "%s"}\n' "$1" > "$3/config.yaml"
    }
    nested="$(rendered HEAD dev apps/api)"
    flat="$(rendered HEAD dev apps-api)"
    [[ "$nested" != "$flat" ]]
    if cmp -s "$nested" "$flat"; then exit 1; fi
    [[ "$(cache_key dev apps/api)" != "$(cache_key dev-apps api)" ]]
    nested="$(hydrated HEAD hydrated-manifests/apps/api)"
    flat="$(hydrated HEAD hydrated-manifests/apps-api)"
    [[ "$nested" != "$flat" ]]
    grep -qxF '== "hidden.yaml"' "$nested"
    grep -qxF '== ".gitattributes"' "$nested"
    grep -qxF '== "other.yaml"' "$flat"
)
echo 'Render and hydrated caches distinguish paths; export-ignore cannot hide committed files'

# A squash merge of a hydration pull request puts Co-authored-by after a blank line, which takes Hydrated-From out of git's trailers.
mkdir -p "$temporary/trailers" && cd "$temporary/trailers"
git init --quiet -b main
source_sha=0123456789abcdef0123456789abcdef01234567
for message in "Hydrate demo 1.0.0 for dev"$'\n\n'"Hydrated-From: $source_sha"$'\n'"Chart-Version: 1.0.0" \
    "Hydrate demo 1.0.0 for dev (#7)"$'\n\n'"Hydrated-From: $source_sha"$'\n'"Chart-Version: 1.0.0"$'\n\n'"Co-authored-by: bot <bot@example.invalid>"; do
    git -c user.name=test -c user.email=test@example.invalid commit --quiet --allow-empty -m "$message"
    [[ "$(hydrated_from HEAD)" == "$source_sha" ]]
done
git -c user.name=test -c user.email=test@example.invalid commit --quiet --allow-empty -m 'Hydrate demo'$'\n\n''Hydrated-From: not-a-sha'
[[ -z "$(hydrated_from HEAD)" ]]
echo 'The rendered commit is read from Hydrated-From, also after a squash merge, and nothing else'

# The labeller renders byte for byte what helm-hydration.yaml hydrates, checked against the goldens of test-helm-hydration.yaml.
cd "$temporary"
mkdir -p golden-check/tests
cp -r "$root/tests/fixtures" golden-check/tests/
cd golden-check
for spec in tests/fixtures/single-chart:1 tests/fixtures/monorepo:2; do
    while IFS= read -r config; do
        chart_dir="$(dirname "$config")"
        chart="$(yq 'explode(.) | .name' "$chart_dir/Chart.yaml")"
        while IFS= read -r environment; do
            render_tree "$chart_dir" "$environment" "$temporary/rendered/hydrated-$chart-$environment"
        done < <(yq -r 'explode(.) | .environments | keys | .[]' "$config")
    done < <(find "${spec%:*}" -maxdepth "${spec#*:}" -name helm-config.yaml | sort)
done
diff -r "$root/tests/golden" "$temporary/rendered"
echo 'The labeller renders the hydration goldens byte for byte'

# The branch version, as helm-hydration.yaml names the pull request branch.
mkdir -p "$work/tree-abc"
cp -r "$temporary/golden-check/tests" "$work/tree-abc/"
BUNDLE_PATCHES=true
[[ "$(branch_version abc tests/fixtures/monorepo/service-a)" == 2.1.x ]]
[[ "$(branch_version abc tests/fixtures/single-chart)" == 1.4.x ]]
BUNDLE_PATCHES=false
[[ "$(branch_version abc tests/fixtures/single-chart)" == 1.4.2 ]]
echo 'The branch version follows primaryDependency, Chart.lock and bundle-patches-in-one-pr'

[[ "$(version_order 1.2.3-rc.1 1.2.3)" == -1 ]]
[[ "$(version_order 1.2.3 1.2.3-rc.1)" == 1 ]]
[[ "$(version_order 1.2.3-alpha.2 1.2.3-alpha.10)" == -1 ]]
[[ "$(version_order 1.2.3-9 1.2.3-alpha)" == -1 ]]
[[ "$(version_order 1.2.3-alpha 1.2.3-alpha.1)" == -1 ]]
[[ "$(version_order 1.2.3+build.1 1.2.3+build.2)" == 0 ]]
[[ "$(version_order 1.2.3-rc.x 1.2.3)" == -1 ]]
[[ "$(version_order 1.2.3 1.2.3-rc.x)" == 1 ]]
[[ "$(version_order 1.2.3+build.x 1.2.3)" == 0 ]]
[[ "$(version_order 1.2.3-rc.x 1.2.3+build.x)" == -1 ]]
[[ "$(version_order 1.2.x 1.10.x)" == -1 ]]
[[ "$(version_order 9007199254740993.0.0 9007199254740992.0.0)" == 1 ]]
if version_order 1.2.3-01 1.2.3 > /dev/null 2>&1; then exit 1; fi
if version_order 1.2.x 1.2.3 > /dev/null 2>&1; then exit 1; fi
if version_order invalid 1.2.3 > /dev/null 2>&1; then exit 1; fi
[[ "$(version_order v1.21.x v1.22.x)" == -1 ]]
[[ "$(version_order v1.21.4 v1.21.3)" == 1 ]]
[[ "$(version_order v1.21.3 1.21.3)" == 0 ]]
if version_order vv1.2.3 1.2.3 > /dev/null 2>&1; then exit 1; fi
echo 'Version ordering follows SemVer prerelease precedence, separately compares bundled branches and ignores a leading v'

prefix=hydration-pull-request/dev-
[[ "$(head_version '{"head":{"ref":"hydration-pull-request/dev-1.21.x"}}' "$prefix")" == 1.21.x ]]
[[ "$(head_version '{"head":{"ref":"hydration-pull-request/dev-v1.21.x"}}' "$prefix")" == v1.21.x ]]
[[ -z "$(head_version '{"head":{"ref":"hydration-pull-request/dev-loki-6.4.x"}}' "$prefix")" ]]
[[ -z "$(head_version '{"head":{"ref":"hydration-pull-request/prod-1.21.x"}}' "$prefix")" ]]
echo 'The branch version is read from the pull request branch, with or without a leading v'

check_workflow_revision() (
    local metadata="$1" expected="$2"
    export GITHUB_RUN_ID=123
    export GITHUB_OUTPUT="$temporary/workflow-output"
    export WORKFLOW_PATH=steadforce/steadops-workflows/.github/workflows/label-renovate-hydration.yaml
    : > "$GITHUB_OUTPUT"
    gh() {
        [[ "$*" == 'api repos/example/platform/actions/runs/123' ]] || return 1
        printf '%s\n' "$metadata"
    }
    source <(yq -r '.jobs.label.steps[] | select(.id == "workflow") | .run' "$root/.github/workflows/label-renovate-hydration.yaml")
    [[ "$(< "$GITHUB_OUTPUT")" == "sha=$expected" ]]
)
workflow_sha=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
workflow_metadata="$(jq -cn --arg sha "$workflow_sha" '{referenced_workflows:[
    {path:"steadforce/steadops-workflows/.github/workflows/helm-hydration.yaml@v4.3.0",sha:"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},
    {path:"steadforce/steadops-workflows/.github/workflows/label-renovate-hydration.yaml@v4.4.0",sha:$sha}
]}')"
check_workflow_revision "$workflow_metadata" "$workflow_sha"
if check_workflow_revision '{"referenced_workflows":[]}' "$workflow_sha" 2>/dev/null; then exit 1; fi
if check_workflow_revision "$(jq '.referenced_workflows[1].sha = "not-a-sha"' <<< "$workflow_metadata")" "$workflow_sha" 2>/dev/null; then exit 1; fi
if check_workflow_revision "$(jq '.referenced_workflows += [.referenced_workflows[1] | .sha = "cccccccccccccccccccccccccccccccccccccccc"]' <<< "$workflow_metadata")" "$workflow_sha" 2>/dev/null; then exit 1; fi
echo 'Reusable workflow revision resolves uniquely and fails closed on missing, invalid or ambiguous metadata'

check_release_preflight() (
    export RELEASE_BRANCH="$1" RELEASE_VERSION="$2"
    local existing_tag="${3:-}"
    gh() { printf '%s\n' "$existing_tag"; }
    source <(yq -r '.jobs.preflight.steps[] | .run' "$root/.github/workflows/release.yaml")
)
check_release_preflight refs/heads/main v4.4.0
if check_release_preflight refs/heads/feature v4.4.0 2>/dev/null; then exit 1; fi
if check_release_preflight refs/heads/main invalid 2>/dev/null; then exit 1; fi
if check_release_preflight refs/heads/main v4.4.0 refs/tags/v4.4.0 2>/dev/null; then exit 1; fi
echo 'Release preflight rejects feature branches, invalid versions and existing tags'

# The script defaults every variable it reads, so a name the workflow misspells falls back in silence; RETRY_SECONDS is for the tests.
workflow="$root/.github/workflows/label-renovate-hydration.yaml"
mapped="$(yq -r '.jobs.label.steps[-1].env | keys | .[]' "$workflow")"
while IFS= read -r variable; do
    [[ "$variable" == RETRY_SECONDS ]] || grep -qxF "$variable" <<< "$mapped" \
        || { echo "$variable is read by the script but not set by the workflow's last step" >&2; exit 1; }
done < <(sed -nE 's/^([A-Z_]+)="\$\{[A-Z_]+:-.*/\1/p' "$root/scripts/label-renovate-hydration.sh")
while IFS= read -r input; do
    grep -qE "inputs\.$input([^A-Za-z0-9_-]|$)" "$workflow" || { echo "the input $input is declared but never used" >&2; exit 1; }
done < <(yq -r '.on.workflow_call.inputs | keys | .[]' "$workflow")
echo 'The workflow sets every variable the script reads and uses every input it declares'
