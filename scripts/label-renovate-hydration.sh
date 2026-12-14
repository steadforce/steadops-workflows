#!/usr/bin/env bash
# Labels hydration pull requests that carry exactly one eligible Renovate chart update, or an unbroken run of them, by rendering the chart as helm-hydration.yaml does; usage: label-renovate-hydration.sh <source commit>
set -euo pipefail

SOURCE_BRANCH="${SOURCE_BRANCH:-main}"
CHARTS_ROOT="${CHARTS_ROOT:-.}"
DISCOVERY_DEPTH="${DISCOVERY_DEPTH:-1}"
BUNDLE_PATCHES="${BUNDLE_PATCHES:-true}"
LAYOUT="${LAYOUT:-}"
RENOVATE_AUTHOR="${RENOVATE_AUTHOR:-renovate[bot]}"
ELIGIBLE_UPDATE_LABELS="${ELIGIBLE_UPDATE_LABELS:-}"
[[ -n "$ELIGIBLE_UPDATE_LABELS" ]] || ELIGIBLE_UPDATE_LABELS='["update:patch","update:minor"]'
# Labels that keep a pull request with a person although it carries an eligible one; update:major always does.
MANUAL_UPDATE_LABELS="${MANUAL_UPDATE_LABELS:-}"
[[ -n "$MANUAL_UPDATE_LABELS" ]] || MANUAL_UPDATE_LABELS='[]'
# Whether an update may change the chart's values files as well, which is where Renovate updates the images a chart pins.
VALUES_UPDATES="${VALUES_UPDATES:-false}"
# Pod template annotations a chart fills with a random value on every render, such as rollme; dropped from both sides of the comparison.
IGNORED_POD_ANNOTATIONS="${IGNORED_POD_ANNOTATIONS:-}"
[[ -n "$IGNORED_POD_ANNOTATIONS" ]] || IGNORED_POD_ANNOTATIONS='[]'
RETRY_SECONDS="${RETRY_SECONDS:-10}"
readonly LABEL=renovate-hydration MARKER='<!-- renovate-hydration -->' LABELLER='github-actions[bot]'
readonly BLOCKED=gatekeeper-blocked GATEKEEPER_MARKER='<!-- gatekeeper-'
# Fixed in helm-hydration.yaml, so not inputs here.
readonly MANIFEST_ROOT=hydrated-manifests ENVIRONMENT_PREFIX=environments/ BRANCH_PREFIX=hydration-pull-request/
# Renovate updates of a chart often land faster than a cluster deploys them; this many in a row still count as one.
readonly MAX_CHAIN=10
# First-parent commits a check walks back at most, whatever they touch; a commit whose render inputs are unchanged costs no render.
MAX_SCAN=100
# Runs that queue up replace each other, so every run looks back over recent merges instead of trusting one commit.
readonly RECENT_COMMITS=20
# Chart repositories time out now and then; one failed fetch should not cost an update its label.
readonly RENDER_ATTEMPTS=3
# The CRD post-processing of helm-hydration.yaml, verbatim.
readonly CRD_ANNOTATIONS='
    select(.kind == "CustomResourceDefinition" and
      .metadata.annotations["argocd.argoproj.io/sync-options"] == null)
      .metadata.annotations["argocd.argoproj.io/sync-options"] = "ServerSideApply=true" |
    select(.kind == "CustomResourceDefinition" and .metadata.annotations["argocd.argoproj.io/sync-options"] != null and
      (.metadata.annotations["argocd.argoproj.io/sync-options"] |
      contains("ServerSideApply=") | not))
      .metadata.annotations["argocd.argoproj.io/sync-options"] |= . + ",ServerSideApply=true" |
    select(.kind == "CustomResourceDefinition" and .metadata.annotations["argocd.argoproj.io/sync-wave"] == null)
      .metadata.annotations["argocd.argoproj.io/sync-wave"] = "-1"
'
repo="${GITHUB_REPOSITORY:?}"

api_list() { gh api "$1" --paginate --slurp | jq 'add // []'; }
pull_files() {
    if [[ -n "${2:-}" ]]; then
        git diff --no-ext-diff --no-textconv --no-renames --name-only "$2^1" "$2" --
    else
        api_list "repos/$repo/pulls/$1/files?per_page=100" | jq -er '
            if length >= 3000 then error("PR file list may be truncated")
            else [.[] | .filename, (.previous_filename // empty)] | unique[] end'
    fi
}
comments_of() { api_list "repos/$repo/issues/$1/comments?per_page=100"; }
labeller_comment() {
    comments_of "$1" | jq -c --arg marker "$MARKER" --arg user "$LABELLER" \
        '[.[] | select(.user.login == $user and (.body | startswith($marker)))] | last // {}'
}
source_of() {
    labeller_comment "$1" | jq -r '.body // ""' | sed -n 's/^Source: `\([0-9a-f]\{40\}\)`.*/\1/p' | head -1
}
upsert_comment() {
    local pr="$1" body="$MARKER"$'\n'"$2" existing id
    existing="$(labeller_comment "$pr")" || return 1
    id="$(jq -r '.id // empty' <<< "$existing")"
    if [[ -z "$id" ]]; then
        gh api --method POST "repos/$repo/issues/$pr/comments" -f body="$body" > /dev/null
    elif [[ "$(jq -r .body <<< "$existing")" != "$body" ]]; then
        gh api --method PATCH "repos/$repo/issues/comments/$id" -f body="$body" > /dev/null
    fi
}
# The gatekeepers stop maintaining a pull request once the label is gone, so their comment and block label would go stale.
release_from_gatekeepers() {
    local pr="$1" id body
    comments_of "$pr" | jq -r --arg marker "$GATEKEEPER_MARKER" --arg label "$LABEL" '.[] | select(.body | startswith($marker))
        | ((.body | split("\n") | first) + "\nNo longer handled by the gatekeepers: the `" + $label + "` label was removed, see the comment of the labeller.") as $new
        | select(.body != $new) | [.id, ($new | @base64)] | @tsv' \
        | while IFS=$'\t' read -r id body; do
            gh api --method PATCH "repos/$repo/issues/comments/$id" -f body="$(base64 -d <<< "$body")" > /dev/null
        done
    gh pr edit "$pr" --repo "$repo" --remove-label "$BLOCKED" > /dev/null 2>&1 || true
}
# Cached per run: every check walks the same commits of the source branch, and each lookup is an API call.
merged_pull_request() {
    local cache="$work/pulls-$1-${2:-none}"
    if [[ ! -f "$cache" ]]; then
        api_list "repos/$repo/commits/$1/pulls?per_page=100" | jq -c --arg branch "$SOURCE_BRANCH" --arg commit "$1" --arg integrated "${2:-}" \
            '[.[] | select(.merged_at != null and .base.ref == $branch)]
            | (map(select(.merge_commit_sha == $commit)) + map(select($integrated != "" and .merge_commit_sha == $integrated)))
            | first // empty' > "$cache.tmp" || return 1
        mv "$cache.tmp" "$cache"
    fi
    cat "$cache"
}

# A path inside a chart directory, which is . for a chart at the repository root.
in_chart() { if [[ "$1" == . ]]; then printf '%s\n' "$2"; else printf '%s/%s\n' "$1" "$2"; fi; }
# The chart directories helm-hydration.yaml discovers at a commit (find charts-root -maxdepth depth), without ./.
charts_at() {
    local root="${CHARTS_ROOT#./}"
    root="${root%/}"
    [[ "$root" != . ]] || root=""
    git ls-tree -r --name-only "$1" -- ${root:+"$root"} | jq -Rr --arg root "$root" --argjson depth "$DISCOVERY_DEPTH" '
        select(split("/")[-1] == "helm-config.yaml")
        | select((if $root == "" then . else ltrimstr($root + "/") end | split("/") | length) <= $depth)
        | split("/")[0:-1] | if length == 0 then "." else join("/") end'
}
multi_chart_at() { [[ "$(charts_at "$1" | wc -l)" -gt 1 ]]; }
chart_name() { git show "$1:$(in_chart "$2" Chart.yaml)" | yq 'explode(.) | .name'; }
# Where helm-hydration.yaml puts the chart's manifests on an environment branch.
manifest_dir() {
    if multi_chart_at "$1"; then
        printf '%s/%s\n' "$MANIFEST_ROOT" "$(chart_name "$1" "$2")"
    else
        printf '%s\n' "$MANIFEST_ROOT"
    fi
}
# The version in the chart's hydration branch name, read like helm-hydration.yaml does from the lock file of a rendered commit.
branch_version() {
    local tree="$work/tree-$1" chart_dir="$2" dependency version
    # A render shared with another commit leaves no checkout of this one; the lock file needs its dependencies installed.
    if [[ ! -f "$tree/$(in_chart "$chart_dir" Chart.lock)" ]]; then
        [[ -d "$tree" ]] || git worktree add --quiet --detach "$tree" "$1" || return 1
        (cd "$tree" && build_dependencies "$chart_dir" > /dev/null) || return 1
    fi
    dependency="$(yq 'explode(.) | .primaryDependency // ""' "$tree/$(in_chart "$chart_dir" helm-config.yaml)")" || return 1
    [[ -n "$dependency" ]] || dependency="$(yq 'explode(.) | .name' "$tree/$(in_chart "$chart_dir" Chart.yaml)")" || return 1
    if [[ -f "$tree/$(in_chart "$chart_dir" Chart.lock)" ]]; then
        version="$(DEP_NAME="$dependency" yq '.dependencies[] | select(.name == strenv(DEP_NAME)) | .version' "$tree/$(in_chart "$chart_dir" Chart.lock)")" || return 1
    else
        version="$(yq 'explode(.) | .version' "$tree/$(in_chart "$chart_dir" Chart.yaml)")" || return 1
    fi
    [[ -n "$version" ]] || return 1
    if [[ "$BUNDLE_PATCHES" == true ]]; then
        version="$(cut -d. -f1,2 <<< "$version").x"
    fi
    printf '%s\n' "$version"
}
# The version a hydration pull request's branch names after the given prefix; empty for another chart's or environment's branch.
head_version() {
    jq -r --arg prefix "$2" '.head.ref | select(startswith($prefix)) | ltrimstr($prefix) | select(test("^v?[0-9]+\\.[0-9]+\\."))' <<< "$1"
}
# Charts versioned like v1.2.3 keep the v in their branch name, as helm-hydration.yaml takes the version from the lock file; it plays no part in the order.
version_order() {
    jq -ner --arg left "${1#v}" --arg right "${2#v}" '
        def numeric: [length, .];
        def is_bundled: test("^(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)\\.x$");
        def bundled:
            capture("^(?<major>0|[1-9][0-9]*)\\.(?<minor>0|[1-9][0-9]*)\\.x$")
            | [(.major | numeric), (.minor | numeric)];
        def semver:
            capture("^(?<major>0|[1-9][0-9]*)\\.(?<minor>0|[1-9][0-9]*)\\.(?<patch>0|[1-9][0-9]*)(?:-(?<pre>[0-9A-Za-z-]+(?:\\.[0-9A-Za-z-]+)*))?(?:\\+[0-9A-Za-z-]+(?:\\.[0-9A-Za-z-]+)*)?$") as $version
            | ($version.pre // "" | if . == "" then [] else split(".") end) as $pre
            | select(all($pre[]; (test("^[0-9]+$") | not) or test("^(0|[1-9][0-9]*)$")))
            | [($version.major | numeric), ($version.minor | numeric), ($version.patch | numeric),
               (if $pre == [] then 1 else 0 end),
               ($pre | map(if test("^[0-9]+$") then [0, numeric] else [1, .] end))];
        if ($left | is_bundled) and ($right | is_bundled) then
            [($left | bundled), ($right | bundled)]
        elif ($left | is_bundled) or ($right | is_bundled) then
            error("bundled and concrete versions are not comparable")
        else [($left | semver), ($right | semver)] end
        | select(length == 2)
        | if .[0] < .[1] then -1 elif .[0] > .[1] then 1 else 0 end'
}
# A chart's dependency lists at a commit: Chart.yaml, and requirements.yaml, which Helm still reads for apiVersion v1 charts.
dependency_files() {
    local file
    for file in Chart.yaml requirements.yaml; do
        git show "$1:$(in_chart "$2" "$file")" 2> /dev/null && printf '\n---\n'
    done
    return 0
}
# The first render input of a chart at a commit that no commit records, as "<input><tab><what it is>"; nothing when there is none.
# That is an absolute file:// dependency, or a file:// dependency or value file outside the repository; dependencies inside it are followed.
unrecorded_input() {
    local commit="$1" path dependency resolved value_file status
    local -a queue=("$2")
    local -A seen=()
    while [[ "${#queue[@]}" -gt 0 ]]; do
        path="${queue[0]}"
        queue=("${queue[@]:1}")
        [[ -z "${seen[$path]:-}" ]] || continue
        seen[$path]=1
        while IFS= read -r dependency; do
            if [[ "$dependency" == /* ]]; then
                printf 'file://%s\tan absolute path\n' "$dependency"
                return 0
            fi
            status=0
            resolved="$(resolve_path "$commit" "$path" "$dependency")" || status=$?
            case "$status" in
                0) queue+=("$resolved") ;;
                3) printf 'file://%s\ta path outside the repository\n' "$dependency"
                   return 0 ;;
                # Behind a symlink it cannot be followed; render_inputs then leaves the commit without a key.
            esac
        done < <(dependency_files "$commit" "$path" \
            | yq -N -r 'explode(.) | .dependencies[]? | .repository | select(test("^file://")) | sub("^file://"; "")')
    done
    while IFS= read -r value_file; do
        status=0
        resolve_path "$commit" "$2" "$value_file" > /dev/null || status=$?
        if [[ "$status" -eq 3 ]]; then
            printf '%s\ta value file outside the repository\n' "$value_file"
            return 0
        fi
    done < <(git show "$commit:$(in_chart "$2" helm-config.yaml)" 2> /dev/null | yq -N -r 'explode(.) | .environments[]?.valueFiles[]?')
}
# Whether a chart renders at a commit as it did then; a render would read today's content of an unrecorded input, so it sets HOLDS_REASON.
renderable() {
    local input
    input="$(unrecorded_input "$1" "$2")"
    [[ -n "$input" ]] || return 0
    HOLDS_REASON="the chart reads \`${input%%$'\t'*}\` at ${1:0:7}, ${input#*$'\t'}, which no commit records, so it cannot be rendered as it was"
    return 1
}
# A path relative to a directory, resolved one component at a time against a commit's tree as the filesystem would; status 3 outside the repository, 1 through a symlink.
resolve_path() {
    local commit="$1" part mode
    local -a stack=() parts=()
    [[ "$2" == . ]] || IFS=/ read -ra stack <<< "$2"
    IFS=/ read -ra parts <<< "$3"
    for part in "${parts[@]}"; do
        case "$part" in
            ""|.) ;;
            ..)
                [[ "${#stack[@]}" -gt 0 ]] || return 3
                unset 'stack[-1]' ;;
            *)
                stack+=("$part")
                # A symlink's .. is its target's parent, which text resolution would miss.
                mode="$(IFS=/; git ls-tree "$commit" -- "${stack[*]}" | cut -d' ' -f1)"
                [[ "$mode" != 120000 ]] || return 1 ;;
        esac
    done
    if [[ "${#stack[@]}" -eq 0 ]]; then
        printf '.\n'
    else
        (IFS=/; printf '%s\n' "${stack[*]}")
    fi
}
# Every path a render of the chart at a commit reads: its directory, its file:// dependencies recursively and its value files.
# Resolved against the commit's tree, never the checkout; a symlink on the way leaves no key.
render_inputs() {
    local commit="$1" chart_dir="$2" path dependency
    local -a queue=("$chart_dir")
    local -A seen=()
    while [[ "${#queue[@]}" -gt 0 ]]; do
        path="${queue[0]}"
        queue=("${queue[@]:1}")
        [[ -z "${seen[$path]:-}" ]] || continue
        seen[$path]=1
        printf '%s\n' "$path"
        while IFS= read -r dependency; do
            # Helm reads file:///... as absolute; nothing in a commit's tree says what is there.
            [[ "$dependency" != /* ]] || return 1
            dependency="$(resolve_path "$commit" "$path" "$dependency")" || return 1
            queue+=("$dependency")
        done < <(dependency_files "$commit" "$path" \
            | yq -N -r 'explode(.) | .dependencies[]? | .repository | select(test("^file://")) | sub("^file://"; "")')
    done
    while IFS= read -r path; do
        path="$(resolve_path "$commit" "$chart_dir" "$path")" || return 1
        printf '%s\n' "$path"
    done < <(git show "$commit:$(in_chart "$chart_dir" helm-config.yaml)" 2> /dev/null | yq -N -r 'explode(.) | .environments[]?.valueFiles[]?')
}
# A key that changes whenever anything a render of the chart reads changes; empty when that cannot be told.
input_key() {
    local commit="$1" chart_dir="$2" inputs path prefix part object
    local -a paths=() prefixes=() parts=()
    inputs="$(render_inputs "$commit" "$chart_dir" | LC_ALL=C sort -u)" || return 0
    mapfile -t paths <<< "$inputs"
    for path in "${paths[@]}"; do
        prefix=""
        IFS=/ read -ra parts <<< "$path"
        for part in "${parts[@]}"; do
            prefix="${prefix:+$prefix/}$part"
            [[ "$prefix" == . ]] || prefixes+=("$prefix")
        done
    done
    # Helm follows symlinks, and a symlink's blob does not change with its target: a commit that has one on or below an input renders every time.
    # awk reads to the end: grep -q would stop early and fail the pipeline with SIGPIPE under pipefail.
    if { [[ "${#prefixes[@]}" -eq 0 ]] || git ls-tree "$commit" -- "${prefixes[@]}"; git ls-tree -r "$commit" -- "${paths[@]}"; } \
        | awk '$1 == "120000" { found = 1 } END { exit !found }'; then
        return 0
    fi
    while IFS= read -r path; do
        if [[ "$path" == . ]]; then
            object="$(git rev-parse --verify --quiet "$commit^{tree}")" || object=missing
        else
            object="$(git rev-parse --verify --quiet "$commit:$path")" || object=missing
        fi
        printf '%s %s\n' "$path" "$object"
    done <<< "$inputs" | sha256sum | cut -d' ' -f1
}

cache_key() { printf '%s\0' "$@" | sha256sum | cut -d' ' -f1; }
# Drops IGNORED_POD_ANNOTATIONS from every pod template, whichever workload or CronJob holds it; a document without one passes unchanged.
without_ignored_annotations() {
    if [[ "$IGNORED_POD_ANNOTATIONS" == '[]' ]]; then
        cat
        return
    fi
    jq -c --argjson ignored "$IGNORED_POD_ANNOTATIONS" '
        reduce (paths(objects) | select(.[-1] == "template")) as $template (.;
            if (getpath($template + ["metadata", "annotations"]) | type) == "object"
            then delpaths([$ignored[] as $key | $template + ["metadata", "annotations", $key]])
            else . end)'
}
canonical() {
    local directory="$1" file
    [[ -d "$directory" ]] || return 0
    while IFS= read -r -d '' file; do
        # JSON-encoded: a raw name could carry a newline and a fake boundary to the next file.
        printf '== %s\n' "$(jq -nr --arg file "$file" '$file | @json')"
        case "$file" in
            *.yaml|*.yml|*.json) yq -o=json -I=0 'sort_keys(..)' "$directory/$file" | without_ignored_annotations || return 1 ;;
            *) sha256sum < "$directory/$file" || return 1 ;;
        esac
    done < <(find "$directory" -type f -printf '%P\0' | LC_ALL=C sort -z)
}
# Up to three files whose documents differ between two canonical renders.
differing_files() {
    diff <(awk '/^== /{f=substr($0,4)} {print f "\t" $0}' "$1") <(awk '/^== /{f=substr($0,4)} {print f "\t" $0}' "$2") \
        | sed -n 's/^[<>] \([^\t]*\)\t.*/\1/p' | jq -Rr 'fromjson | if test("[[:cntrl:]]") then @json else . end' \
        | LC_ALL=C sort -u | head -3 | sed 's/.*/`&`/' | paste -sd, - | sed 's/,/, /g'
}
# The first manifest entry below a directory that the labeller does not accept: a symlink, a submodule or a name with a control character.
unsupported_entry() {
    local entry metadata mode type path
    while IFS= read -r -d '' entry; do
        metadata="${entry%%$'\t'*}"
        path="${entry#*$'\t'}"
        read -r mode type _ <<< "$metadata"
        if [[ "$type" != blob || ( "$mode" != 100644 && "$mode" != 100755 ) ]]; then
            printf '`%s` (%s %s)\n' "$(jq -nr --arg path "$path" '$path | @json')" "$mode" "$type"
            return 0
        fi
        if [[ "$path" == *[[:cntrl:]]* ]]; then
            printf '`%s`, a name with a control character\n' "$(jq -nr --arg path "$path" '$path | @json')"
            return 0
        fi
    done < <(git ls-tree -r -z "$1" -- "$2")
}
# Installs a chart's dependencies the way helm-hydration.yaml does, from the root of a checkout.
build_dependencies() {
    local chart_dir="$1" repository
    while IFS= read -r repository; do
        [[ "$repository" == http://* || "$repository" == https://* ]] || continue
        grep -qxF "$repository" "$work/repositories" 2> /dev/null && continue
        helm repo add "repo-$(printf '%s' "$repository" | sha256sum | cut -c1-12)" "$repository" --force-update > /dev/null || return 1
        printf '%s\n' "$repository" >> "$work/repositories"
    done < <(yq -N -r 'explode(.) | .dependencies[]? | .repository' "$(in_chart "$chart_dir" Chart.yaml)")
    if [[ -f "$(in_chart "$chart_dir" Chart.lock)" ]]; then
        helm dependency build --skip-refresh "$chart_dir" > /dev/null || return 1
    else
        helm dependency update --skip-refresh "$chart_dir" > /dev/null || return 1
    fi
}
# Renders a chart for an environment into $3 the way helm-hydration.yaml does, from the root of a checkout.
render_tree() {
    local chart_dir="$1" environment="$2" output="$3" config release namespace apis value_files manifest
    local -a arguments=()
    config="$(in_chart "$chart_dir" helm-config.yaml)"
    release="$(yq 'explode(.) | .releaseName // ""' "$config")" || return 1
    namespace="$(yq 'explode(.) | .namespace // ""' "$config")" || return 1
    [[ -n "$release" && -n "$namespace" ]] || { echo "$config names no releaseName or namespace" >&2; return 1; }
    build_dependencies "$chart_dir" || return 1
    apis="$(hydration="$environment" yq 'explode(.) | (.environments.[env(hydration)].apis // []) | @csv' "$config")" || return 1
    value_files="$(hydration="$environment" chart_dir="$chart_dir" yq 'explode(.) | (.environments.[env(hydration)].valueFiles // []) | map(env(chart_dir) + "/" + .) | @csv' "$config")" || return 1
    [[ -z "$apis" ]] || arguments+=(-a "$apis")
    [[ -z "$value_files" ]] || arguments+=(-f "$value_files")
    helm template "$release" "$chart_dir" "${arguments[@]}" -n "$namespace" \
        --output-dir "$output" --include-crds --release-name --skip-tests > /dev/null || return 1
    # Only files holding a CRD, like helm-hydration.yaml: yq -i rewrites a whole file in its own formatting.
    while IFS= read -r -d '' manifest; do
        grep -qE '^kind:[[:space:]]*["'\'']?CustomResourceDefinition["'\'']?[[:space:]]*$' "$manifest" || continue
        yq -i "$CRD_ANNOTATIONS" "$manifest" || return 1
    done < <(find "$output" -type f \( -name '*.yaml' -o -name '*.yml' \) -print0)
}
# The canonical render of a chart at a commit for an environment, cached by its inputs; empty where the commit does not hydrate it, status 2 when it cannot be rendered.
rendered() {
    local commit environment="$2" chart_dir="$3" tree output attempt key
    commit="$(git rev-parse --verify --quiet "$1^{commit}")" || return 2
    tree="$work/tree-$commit"
    # Commits with the same render inputs share one render, so commits elsewhere in a monorepo cost none.
    key="$(input_key "$commit" "$chart_dir")"
    output="$work/render-$(cache_key "${key:-commit $commit}" "$environment" "$chart_dir")"
    if [[ ! -f "$output.canonical" ]]; then
        if ! git show "$commit:$(in_chart "$chart_dir" helm-config.yaml)" 2> /dev/null \
            | environment="$environment" yq -e 'explode(.) | .environments.[env(environment)] != null' > /dev/null 2>&1; then
            : > "$output.canonical"
            printf '%s\n' "$output.canonical"
            return 0
        fi
        [[ -d "$tree" ]] || git worktree add --quiet --detach "$tree" "$commit" || return 2
        for (( attempt = 1; ; attempt++ )); do
            rm -rf "$output"
            (cd "$tree" && render_tree "$chart_dir" "$environment" "$output") && break
            (( attempt < RENDER_ATTEMPTS )) || return 2
            sleep "$RETRY_SECONDS"
        done
        canonical "$output" > "$output.canonical.tmp" || return 2
        mv "$output.canonical.tmp" "$output.canonical"
    fi
    printf '%s\n' "$output.canonical"
}
# The canonical manifests in a directory of an environment branch ref; empty where the directory does not exist.
hydrated() {
    local ref="$1" directory="$2" output commit entry metadata mode type object path
    commit="$(git rev-parse --verify "$ref^{tree}")" || return 2
    output="$work/hydrated-$commit-$(cache_key "$directory")"
    if [[ ! -f "$output.canonical" ]]; then
        mkdir -p "$output"
        git ls-tree -r -z "$commit" -- "$directory" > "$output.tree" || return 2
        while IFS= read -r -d '' entry; do
            metadata="${entry%%$'\t'*}"
            path="${entry#*$'\t'}"
            read -r mode type object <<< "$metadata"
            if [[ "$type" != blob || ( "$mode" != 100644 && "$mode" != 100755 ) ]]; then
                echo "Unsupported Git entry in manifests: $path ($mode $type)" >&2
                return 2
            fi
            mkdir -p "$output/$(dirname "$path")" || return 2
            git cat-file blob "$object" > "$output/$path" || return 2
        done < "$output.tree"
        canonical "$output/$directory" > "$output.canonical.tmp" || return 2
        mv "$output.canonical.tmp" "$output.canonical"
    fi
    printf '%s\n' "$output.canonical"
}

# An archive must be a regular Git blob for a uniquely locked dependency whose version changed.
dependency_archive() {
    local commit="$1" directory="$2" path="$3" ref lock other_lock entry mode type name version other_version archive listing metadata member
    lock="$(in_chart "$directory" Chart.lock)"
    for ref in "$commit^1" "$commit"; do
        git cat-file -e "$ref:$path" 2> /dev/null || continue
        entry="$(git ls-tree "$ref" -- "$path")" || return 1
        read -r mode type _ <<< "$entry"
        [[ "$mode" == 100644 && "$type" == blob ]] || return 1
        if [[ "$ref" == "$commit" ]]; then other_lock="$commit^1:$lock"; else other_lock="$commit:$lock"; fi
        metadata="$(git show "$ref:$lock" | yq -o=json -I=0 '.' | jq -er --arg file "${path##*/}" '
            [.dependencies[]? | select((.name | type) == "string" and (.version | type) == "string")
             | select((.name + "-" + .version + ".tgz") == $file)]
            | if length == 1 then .[0] | [.name, .version] | @tsv else error("ambiguous dependency archive") end')" || return 1
        IFS=$'\t' read -r name version <<< "$metadata"
        [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ && "$version" =~ ^[A-Za-z0-9][A-Za-z0-9.+_-]*$ ]] || return 1
        git show "$ref:$lock" | yq -o=json -I=0 '.' | jq -e --arg name "$name" \
            '[.dependencies[]? | select(.name == $name)] | length == 1' > /dev/null || return 1
        other_version="$(git show "$other_lock" | yq -o=json -I=0 '.' | jq -er --arg name "$name" '
            [.dependencies[]? | select(.name == $name) | .version]
            | if length == 1 and (.[0] | type) == "string" then .[0] else error("ambiguous dependency") end')" || return 1
        [[ "$version" != "$other_version" ]] || return 1
        archive="$work/archive-$(cache_key "$ref" "$path").tgz"
        listing="$archive.list"
        git show "$ref:$path" > "$archive" || return 1
        tar --quoting-style=escape -tzf "$archive" > "$listing" || return 1
        tar --quoting-style=escape -tvzf "$archive" > "$listing.verbose" || return 1
        awk 'substr($0, 1, 1) != "-" && substr($0, 1, 1) != "d" { exit 1 }' "$listing.verbose" || return 1
        [[ "$(LC_ALL=C sort "$listing" | uniq -d | wc -l)" -eq 0 ]] || return 1
        [[ "$(grep -Fxc "$name/Chart.yaml" "$listing")" -eq 1 ]] || return 1
        while IFS= read -r member; do
            [[ "$member" == "$name/"* && "$member" != *[[:cntrl:]\\]* ]] || return 1
            [[ ! "/$member/" =~ /\.\.?/ ]] || return 1
        done < "$listing"
        metadata="$(helm show chart "$archive" | yq -o=json -I=0 '.' | jq -ce --arg name "$name" --arg version "$version" '
            select(.name == $name and (.version | tostring) == $version)')" || return 1
    done
    git cat-file -e "$commit^1:$path" 2> /dev/null || git cat-file -e "$commit:$path" 2> /dev/null
}

# The chart directory an eligible Renovate pull request merged as a commit updates, or the reason on stderr.
renovate_chart_dir() {
    local pull="$1" commit="$2" files integrated directory charts manual path archives
    if [[ "$(jq -r .user.login <<< "$pull")" != "$RENOVATE_AUTHOR" ]]; then
        echo "it was opened by $(jq -r .user.login <<< "$pull"), not $RENOVATE_AUTHOR" >&2
        return 1
    fi
    manual="$(jq -r --argjson manual "$MANUAL_UPDATE_LABELS" '[.labels[].name as $label | $manual + ["update:major"] | select(index($label) != null) | $label] | first // empty' <<< "$pull")" || return 1
    if [[ -n "$manual" ]]; then
        echo "it carries \`$manual\`, which keeps it with a person" >&2
        return 1
    fi
    if ! jq -e --argjson eligible "$ELIGIBLE_UPDATE_LABELS" 'any(.labels[]; .name as $label | $eligible | index($label) != null)' <<< "$pull" > /dev/null; then
        echo "its update type is not one of $(jq -r 'join(", ")' <<< "$ELIGIBLE_UPDATE_LABELS")" >&2
        return 1
    fi
    files="$(pull_files "$(jq -r .number <<< "$pull")")" || return 1
    integrated="$(pull_files "$(jq -r .number <<< "$pull")" "$commit")" || return 1
    files="$(printf '%s\n%s\n' "$files" "$integrated" | LC_ALL=C sort -u)"
    directory="$(jq -Rsr --argjson values "$VALUES_UPDATES" 'split("\n") | map(select(length > 0))
        | if length > 0 and all(test(if $values then "(^|/)(Chart\\.(yaml|lock)|values[^/]*\\.ya?ml)$|(^|/)charts/[A-Za-z0-9][A-Za-z0-9._+-]*\\.tgz$" else "(^|/)Chart\\.(yaml|lock)$|(^|/)charts/[A-Za-z0-9][A-Za-z0-9._+-]*\\.tgz$" end)) then
            map(split("/") | if .[-2] == "charts" and (.[-1] | endswith(".tgz")) then .[0:-2] else .[0:-1] end
                | if length == 0 then "." else join("/") end) | unique | if length == 1 then .[0] else "" end
          else "" end' <<< "$files")"
    if [[ -z "$directory" ]]; then
        if [[ "$VALUES_UPDATES" == true ]]; then
            echo "it changes more than one chart, or files other than its Chart.yaml, Chart.lock and values files or matching vendored archives" >&2
        else
            echo "it changes more than one chart, or files other than its Chart.yaml and Chart.lock or matching vendored archives" >&2
        fi
        return 1
    fi
    # Not piped into grep -q: it stops at the first match, and under pipefail charts_at's SIGPIPE would fail the test.
    charts="$(charts_at "$commit")" || return 1
    if ! grep -qxF -- "$directory" <<< "$charts"; then
        echo "\`$directory\` is not a chart the hydration discovers below \`$CHARTS_ROOT\`" >&2
        return 1
    fi
    archives="$(jq -Rr 'select(test("(^|/)charts/[A-Za-z0-9][A-Za-z0-9._+-]*\\.tgz$"))' <<< "$files")" || return 1
    if [[ -n "$archives" ]]; then
        if ! grep -qxF -- "$(in_chart "$directory" Chart.yaml)" <<< "$files" ||
           ! grep -qxF -- "$(in_chart "$directory" Chart.lock)" <<< "$files"; then
            echo "vendored archives require changes to both Chart.yaml and Chart.lock" >&2
            return 1
        fi
        while IFS= read -r path; do
            if ! dependency_archive "$commit" "$directory" "$path"; then
                echo "vendored archive \`$path\` does not match a uniquely locked dependency update" >&2
                return 1
            fi
        done <<< "$archives"
    fi
    printf '%s\n' "$directory"
}

# The commit a hydration commit $1 was rendered from; read from any line, since a squash merge puts Co-authored-by after a blank line and so out of the trailers.
hydrated_from() {
    git log -1 --format=%B "$1" | sed -n 's/^Hydrated-From: \([0-9a-f]\{40\}\)[[:space:]]*$/\1/p' | tail -1
}
# Whether pull request $1 (JSON) was rendered from a commit of the source branch that RUN_SOURCE does not contain, set as RENDERED_FROM; the run for that commit checks it.
rendered_later() {
    local pr head
    RENDERED_FROM=""
    pr="$(jq -r .number <<< "$1")"
    head="$(jq -r .head.sha <<< "$1")"
    git fetch --quiet origin "+refs/pull/$pr/head:refs/remotes/steadops-pr/$pr" || return 1
    [[ "$(git rev-parse "refs/remotes/steadops-pr/$pr")" == "$head" ]] || return 1
    RENDERED_FROM="$(hydrated_from "$head")"
    [[ -n "$RENDERED_FROM" ]] || return 1
    # A commit merged after the checkout is fetched; one that is not on the source branch tells nothing about the order of runs.
    git cat-file -e "$RENDERED_FROM^{commit}" 2> /dev/null \
        || git fetch --quiet origin "+refs/heads/$SOURCE_BRANCH:refs/remotes/origin/$SOURCE_BRANCH" || return 1
    git merge-base --is-ancestor "$RENDERED_FROM" "origin/$SOURCE_BRANCH" 2> /dev/null || return 1
    ! git merge-base --is-ancestor "$RENDERED_FROM" "$RUN_SOURCE"
}

# Whether pull request $1 is exactly the update merged as $2 of chart $3, or a run of Renovate updates ending in it.
# 0 it is (HOLDS_HEAD, HOLDS_BASE, HOLDS_EARLIER); 1 it is not (HOLDS_REASON); 2 it could not be checked.
holds() {
    local pr="$1" source="$2" chart_dir="$3" pull environment directory tip path entry count=0 after deployed proposed merged before at link link_pr update_tip="$2" matched="" ended="" stopped="" scanned=0
    local -a earlier=()
    HOLDS_HEAD="" HOLDS_BASE="" HOLDS_EARLIER="" HOLDS_REASON=""
    pull="$(gh api "repos/$repo/pulls/$pr")" || return 2
    if [[ "$(jq -r .head.repo.full_name <<< "$pull")" != "$repo" ]]; then
        HOLDS_REASON="its branch is not in $repo"
        return 1
    fi
    environment="$(jq -r .base.ref <<< "$pull")"
    if [[ "$environment" != "$ENVIRONMENT_PREFIX"* ]]; then
        HOLDS_REASON="it does not target an environment branch"
        return 1
    fi
    environment="${environment#"$ENVIRONMENT_PREFIX"}"
    directory="$(manifest_dir "$source" "$chart_dir")" || return 2
    HOLDS_HEAD="$(jq -r .head.sha <<< "$pull")"
    HOLDS_BASE="$(jq -r .base.sha <<< "$pull")"
    git fetch --quiet origin "+refs/heads/$ENVIRONMENT_PREFIX$environment:refs/remotes/steadops-base/$pr" "+refs/pull/$pr/head:refs/remotes/steadops-pr/$pr" || return 2
    # GitHub moves base.sha only when the head is pushed, so it is recorded but not checked against: a merge goes into the branch's tip.
    tip="$(git rev-parse "refs/remotes/steadops-base/$pr")" || return 2
    if [[ "$(git rev-parse "refs/remotes/steadops-pr/$pr")" != "$HOLDS_HEAD" ]]; then
        HOLDS_REASON="its head moved while it was checked"
        return 2
    fi
    git diff --no-ext-diff --no-textconv --no-renames --name-only -z "$tip...$HOLDS_HEAD" -- > "$work/paths-$pr" || return 2
    while IFS= read -r -d '' path; do
        if [[ "$path" != "$directory/"* ]]; then
            HOLDS_REASON="it changes files outside \`$directory\`"
            return 1
        fi
        if [[ "$path" == *[[:cntrl:]]* ]]; then
            HOLDS_REASON="it changes a file whose name contains a control character"
            return 1
        fi
        count=$((count + 1))
    done < "$work/paths-$pr"
    if [[ "$count" -eq 0 ]]; then
        HOLDS_REASON="it has no changed files"
        return 1
    fi
    if ! merged="$(git merge-tree --write-tree "$tip" "$HOLDS_HEAD")"; then
        HOLDS_REASON="its merge into the checked base has conflicts or cannot be verified"
        return 1
    fi
    git diff --no-ext-diff --no-textconv --no-renames --name-only -z "$tip" "$merged" -- > "$work/merge-paths-$pr" || return 2
    while IFS= read -r -d '' path; do
        if [[ "$path" != "$directory/"* ]]; then
            HOLDS_REASON="its merge changes files outside \`$directory\`"
            return 1
        fi
    done < "$work/merge-paths-$pr"
    # What the pull request itself brings in is its fault, not a passing failure, so it is refused rather than left as it is.
    entry="$(unsupported_entry "$merged" "$directory")" || return 2
    if [[ -n "$entry" ]]; then
        HOLDS_REASON="its manifests contain $entry, which the labeller does not accept"
        return 1
    fi
    entry="$(unsupported_entry "$tip" "$directory")" || return 2
    if [[ -n "$entry" ]]; then
        HOLDS_REASON="\`$ENVIRONMENT_PREFIX$environment\` contains $entry, which the labeller does not accept"
        return 1
    fi
    renderable "$source" "$chart_dir" || return 1
    after="$(rendered "$source" "$environment" "$chart_dir")" || return 2
    deployed="$(hydrated "refs/remotes/steadops-base/$pr" "$directory")" || return 2
    proposed="$(hydrated "$merged" "$directory")" || return 2
    # Back from source while every commit is an eligible Renovate update of the chart or leaves this environment's render alone, until the branch matches.
    # MAX_CHAIN bounds the updates in the run, MAX_SCAN the commits walked; render-neutral commits only count toward the second.
    for link in $(git rev-list --first-parent --max-count="$MAX_SCAN" "$source"); do
        scanned=$((scanned + 1))
        git rev-parse --verify --quiet "$link^1" > /dev/null || { stopped=root; break; }
        if [[ "$link" != "$source" ]]; then
            link_pr="$(merged_pull_request "$link" "$update_tip")" || return 2
            if [[ -n "$link_pr" && "$(renovate_chart_dir "$link_pr" "$link" 2> /dev/null)" == "$chart_dir" ]]; then
                update_tip="$(jq -r .merge_commit_sha <<< "$link_pr")"
                if [[ "$update_tip" == "$link" ]]; then
                    if (( ${#earlier[@]} + 1 >= MAX_CHAIN )); then
                        stopped=chain
                        break
                    fi
                    earlier+=("#$(jq -r .number <<< "$link_pr")")
                fi
            else
                renderable "$link" "$chart_dir" && renderable "$link^1" "$chart_dir" || return 1
                at="$(rendered "$link" "$environment" "$chart_dir")" || return 2
                before="$(rendered "$link^1" "$environment" "$chart_dir")" || return 2
                if ! cmp -s "$at" "$before"; then
                    ended="${link:0:7}"
                    stopped=ended
                    break
                fi
            fi
        fi
        renderable "$link^1" "$chart_dir" || return 1
        before="$(rendered "$link^1" "$environment" "$chart_dir")" || return 2
        if cmp -s "$before" "$deployed"; then
            matched="$link"
            break
        fi
    done
    if [[ -z "$matched" && -z "$stopped" && "$scanned" -ge "$MAX_SCAN" ]] && cmp -s "$after" "$proposed"; then
        # Running out of history is no evidence against the pull request.
        HOLDS_REASON="no deployed state of the chart within the last $MAX_SCAN commits of $SOURCE_BRANCH"
        return 2
    fi
    if [[ -z "$matched" && "$stopped" == chain ]]; then
        HOLDS_REASON="more than $MAX_CHAIN Renovate updates of the chart in a row are not deployed to \`$ENVIRONMENT_PREFIX$environment\`; merge the pull request by hand"
        return 1
    fi
    if [[ -z "$matched" ]]; then
        before="$(rendered "$source^1" "$environment" "$chart_dir")" || return 2
        HOLDS_REASON="\`$ENVIRONMENT_PREFIX$environment\` differs from the chart rendered just before the update, in $(differing_files "$before" "$deployed"), and no run of Renovate updates${ended:+ back to $ended, a commit that is not one and changes this environment,} explains it: an earlier change is not deployed yet, or the branch holds an older rendering, so the pull request carries that difference too"
        return 1
    fi
    if ! cmp -s "$after" "$proposed"; then
        HOLDS_REASON="it differs from the chart rendered with the update, in $(differing_files "$after" "$proposed"): a later commit changed the chart as well"
        return 1
    fi
    if [[ "$(gh api "repos/$repo/pulls/$pr" --jq '[.head.sha, .base.sha] | join(" ")')" != "$HOLDS_HEAD $HOLDS_BASE" ]]; then
        HOLDS_REASON="it moved while it was checked"
        return 2
    fi
    if [[ "$(git ls-remote origin "refs/heads/$ENVIRONMENT_PREFIX$environment" | cut -f1)" != "$tip" ]]; then
        HOLDS_REASON="\`$ENVIRONMENT_PREFIX$environment\` moved while it was checked"
        return 2
    fi
    HOLDS_EARLIER="${earlier[*]}"
}

# Labels a pull request holds() vouched for and records the source, head and base the gatekeepers check.
accept() {
    local pr="$1" labelled="$2" source="$3" source_pr="$4" chart="$5" body
    body="Source: \`$source\` (#$source_pr, Renovate update of \`$chart\`)."$'\n'"Head: \`$HOLDS_HEAD\`"$'\n'"Base: \`$HOLDS_BASE\`"$'\n\n'
    if [[ -n "$HOLDS_EARLIER" ]]; then
        body+="Carries this update and the earlier Renovate updates $HOLDS_EARLIER of the same chart, which its environment branch does not have yet, and nothing else, so the gatekeeper of its cluster may merge it."
    else
        body+="Carries this update and nothing else, so the gatekeeper of its cluster may merge it."
    fi
    upsert_comment "$pr" "$body" || return 1
    [[ "$labelled" == true ]] || gh pr edit "$pr" --repo "$repo" --add-label "$LABEL" > /dev/null
}
# Takes the label off a pull request, says why and hands it back from the gatekeepers.
refuse() {
    local pr="$1" labelled="$2" reason="$3"
    echo "::warning::#$pr: $reason"
    [[ "$labelled" != true ]] || gh pr edit "$pr" --repo "$repo" --remove-label "$LABEL" > /dev/null || return 1
    upsert_comment "$pr" "Not merged automatically: $reason. Review it and merge by hand." || return 1
    release_from_gatekeepers "$pr"
}
# Checks a pull request and labels or refuses it; a failed check leaves it as it is until the next run.
verify() {
    local pr="$1" labelled="$2" source="$3" candidate="$4" chart_dir="$5" recorded="${6:-}" status=0 fallback=0 reason older
    holds "$pr" "$source" "$chart_dir" || status=$?
    # A newer update's hydration may still be running: while the update the label was given for still holds, the label stays.
    if [[ "$status" -eq 1 && "$labelled" == true && -n "$recorded" ]]; then
        reason="$HOLDS_REASON"
        older="$(merged_pull_request "$recorded")" || return 1
        if [[ -n "$older" && "$(renovate_chart_dir "$older" "$recorded" 2> /dev/null)" == "$chart_dir" ]]; then
            holds "$pr" "$recorded" "$chart_dir" || fallback=$?
            if [[ "$fallback" -eq 0 ]]; then
                echo "#$pr does not carry the update from ${source:0:7} yet, still the one from ${recorded:0:7}; its label stays"
                accept "$pr" true "$recorded" "$(jq -r .number <<< "$older")" "$(chart_name "$recorded" "$chart_dir")"
                return
            fi
            [[ "$fallback" -eq 1 ]] || status="$fallback"
        fi
        HOLDS_REASON="$reason"
    fi
    case "$status" in
        0) echo "#$pr carries the update from ${source:0:7}${HOLDS_EARLIER:+ with $HOLDS_EARLIER}"
           accept "$pr" "$labelled" "$source" "$(jq -r .number <<< "$candidate")" "$(chart_name "$source" "$chart_dir")" ;;
        1) refuse "$pr" "$labelled" "$HOLDS_REASON" ;;
        *) echo "::warning::#$pr could not be checked against ${source:0:7}${HOLDS_REASON:+: $HOLDS_REASON}, see the log; left as it is" ;;
    esac
}

# Checks the hydration pull requests of one Renovate update, and takes the label off older versions it supersedes.
label_update() {
    local commit="$1" candidate="$2" chart_dir="$3" chart suffix="" pull pr environment labelled version found=0 other newer order recorded
    chart="$(chart_name "$commit" "$chart_dir")"
    ! multi_chart_at "$commit" || suffix="-$chart"
    while IFS= read -r pull; do
        pr="$(jq -r .number <<< "$pull")"
        environment="$(jq -r .base.ref <<< "$pull")"
        environment="${environment#"$ENVIRONMENT_PREFIX"}"
        other="$(head_version "$pull" "$BRANCH_PREFIX$environment$suffix-")"
        [[ -n "$other" ]] || continue
        found=$((found + 1))
        labelled=false
        ! jq -e --arg label "$LABEL" 'any(.labels[]; .name == $label)' <<< "$pull" > /dev/null || labelled=true
        if ! rendered "$commit" "$environment" "$chart_dir" > /dev/null || ! version="$(branch_version "$commit" "$chart_dir")"; then
            # An input outside the repository is usually missing beside the labeller's checkout; that is the chart's fault, not a passing one.
            if ! renderable "$commit" "$chart_dir"; then
                handled[$pr]=1
                refuse "$pr" "$labelled" "$HOLDS_REASON" || return 1
                continue
            fi
            echo "::warning::$chart could not be rendered at ${commit:0:7} for $environment, see the log; #$pr left as it is"
            continue
        fi
        if [[ "$other" != "$version" ]]; then
            if ! order="$(version_order "$other" "$version")"; then
                echo "::warning::#$pr version $other cannot be ordered against $version; deferred to its recorded source"
                continue
            fi
            if [[ "$order" -ge 0 ]]; then
                echo "#$pr is $other, not older than the update's $version; deferred to its recorded source"
                continue
            fi
            newer="$(jq -r --arg head "$BRANCH_PREFIX$environment$suffix-$version" --arg base "$ENVIRONMENT_PREFIX$environment" --arg version "$version" \
                '[.[] | select(.head.ref == $head and .base.ref == $base) | "#\(.number) (`\($version)`)"] | first // empty' <<< "$open")"
            handled[$pr]=1
            refuse "$pr" "$labelled" "superseded by ${newer:-the pull request for \`$version\`}, which the update from \`$commit\` (#$(jq -r .number <<< "$candidate")) goes into; the gatekeepers only merge that one. Merge this one by hand only to deploy \`$other\` first; it is closed once a newer version is merged" || return 1
            continue
        fi
        # A delayed run for an older commit leaves a pull request labelled for a newer update to the check against that update below.
        recorded="$(source_of "$pr")" || return 1
        if [[ -n "$recorded" && "$recorded" != "$commit" ]] && git merge-base --is-ancestor "$commit" "$recorded" 2> /dev/null; then
            echo "#$pr carries the update from ${recorded:0:7}, newer than ${commit:0:7}; checked against that one"
            continue
        fi
        # Without such a label, a pull request the hydration already rendered from a newer commit waits for that commit's run.
        if rendered_later "$pull"; then
            handled[$pr]=1
            echo "#$pr was rendered from ${RENDERED_FROM:0:7}, newer than ${RUN_SOURCE:0:7}; left to the run for that commit"
            continue
        fi
        handled[$pr]=1
        [[ -z "$recorded" ]] || git merge-base --is-ancestor "$recorded" "$commit" 2> /dev/null || recorded=""
        verify "$pr" "$labelled" "$commit" "$candidate" "$chart_dir" "$recorded" || return 1
    done < <(jq -c '.[]' <<< "$open")
    [[ "$found" -gt 0 ]] || echo "No open hydration pull request for $chart: the update renders no change or is deployed"
}

cleanup() {
    local tree
    for tree in "$work"/tree-*; do
        [[ ! -d "$tree" ]] || git worktree remove --force "$tree"
    done
    rm -rf "$work"
}
main() {
    [[ "$#" -eq 1 && "$1" =~ ^[0-9a-f]{40}$ ]] || { echo 'Expected a full source commit SHA' >&2; return 1; }
    jq -e 'type == "array" and length > 0 and all(.[]; type == "string" and length > 0 and . != "update:major")' <<< "$ELIGIBLE_UPDATE_LABELS" > /dev/null \
        || { echo 'eligible-update-labels must be a JSON array of labels other than update:major' >&2; return 1; }
    jq -e --argjson eligible "$ELIGIBLE_UPDATE_LABELS" 'type == "array" and all(.[]; type == "string" and length > 0 and (. as $label | $eligible | index($label) == null))' <<< "$MANUAL_UPDATE_LABELS" > /dev/null \
        || { echo 'manual-update-labels must be a JSON array of labels that are not eligible' >&2; return 1; }
    [[ "$VALUES_UPDATES" == true || "$VALUES_UPDATES" == false ]] || { echo 'values-updates must be true or false' >&2; return 1; }
    jq -e 'type == "array" and all(.[]; type == "string" and length > 0)' <<< "$IGNORED_POD_ANNOTATIONS" > /dev/null \
        || { echo 'ignored-pod-annotations must be a JSON array of annotation names' >&2; return 1; }
    [[ "$CHARTS_ROOT" == . || "$CHARTS_ROOT" =~ ^(\./)?[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*/?$ ]] || { echo "charts-root '$CHARTS_ROOT' is not a relative path" >&2; return 1; }
    [[ "$DISCOVERY_DEPTH" =~ ^[1-9][0-9]*$ ]] || { echo 'chart-discovery-depth must be a positive number' >&2; return 1; }
    [[ "$BUNDLE_PATCHES" == true || "$BUNDLE_PATCHES" == false ]] || { echo 'bundle-patches-in-one-pr must be true or false' >&2; return 1; }
    git merge-base --is-ancestor "$1" "origin/$SOURCE_BRANCH" || { echo "$1 is not on $SOURCE_BRANCH" >&2; return 1; }
    local charts derived
    charts="$(charts_at "$1")"
    [[ -n "$charts" ]] || { echo "No helm-config.yaml below '$CHARTS_ROOT' within depth $DISCOVERY_DEPTH; set charts-root and chart-discovery-depth as in the hydration call" >&2; return 1; }
    derived=single-chart
    ! multi_chart_at "$1" || derived=multi-chart
    # layout is derived like helm-hydration.yaml does; one set by a caller only has to agree.
    if [[ -n "$LAYOUT" && "$LAYOUT" != "$derived" ]]; then
        echo "layout '$LAYOUT' does not match the $(wc -l <<< "$charts") chart(s) found below '$CHARTS_ROOT' within depth $DISCOVERY_DEPTH ($derived); set charts-root and chart-discovery-depth as in the hydration call" >&2
        return 1
    fi
    work="$(mktemp -d)"
    trap cleanup EXIT
    local pull pr source candidate chart_dir commit labelled
    local -A seen=()
    declare -gA handled=()
    RUN_SOURCE="$1"
    gh label create "$LABEL" --repo "$repo" --force --color 0e8a16 --description 'Verified Renovate hydration; cluster gatekeepers may merge' > /dev/null
    open="$(api_list "repos/$repo/pulls?state=open&per_page=100" | jq -c --arg environment "$ENVIRONMENT_PREFIX" --arg branch "$BRANCH_PREFIX" \
        '[.[] | select((.base.ref | startswith($environment)) and (.head.ref | startswith($branch)))]')" || return 1

    echo "::group::Renovate updates among the last $RECENT_COMMITS commits of $SOURCE_BRANCH up to ${1:0:7}"
    for commit in $(git rev-list --first-parent --max-count="$RECENT_COMMITS" "$1"); do
        candidate="$(merged_pull_request "$commit")" || return 1
        [[ -n "$candidate" ]] || continue
        if ! chart_dir="$(renovate_chart_dir "$candidate" "$commit" 2> "$work/reason")"; then
            [[ "$commit" != "$1" ]] || echo "#$(jq -r .number <<< "$candidate") is left to a person: $(< "$work/reason")"
            continue
        fi
        # Only the newest update of a chart can match its hydration pull request.
        [[ -z "${seen[$chart_dir]:-}" ]] || continue
        seen[$chart_dir]=1
        echo "#$(jq -r .number <<< "$candidate") (${commit:0:7}) updates $chart_dir"
        label_update "$commit" "$candidate" "$chart_dir" || return 1
    done
    echo "::endgroup::"
    echo "::group::Other labelled pull requests, against their recorded source"
    while IFS= read -r pull; do
        pr="$(jq -r .number <<< "$pull")"
        # Already checked against the newest update of its chart above.
        [[ -z "${handled[$pr]:-}" ]] || continue
        source="$(source_of "$pr")" || return 1
        if [[ -z "$source" ]] || ! git cat-file -e "$source^{commit}" 2> /dev/null; then
            refuse "$pr" true "it carries no source commit of the labeller" || return 1
            continue
        fi
        # Rendered from a commit this run does not contain and its recorded source neither: the newer run checks it, against what it carries now.
        if rendered_later "$pull" && ! git merge-base --is-ancestor "$RENDERED_FROM" "$source" 2> /dev/null; then
            echo "#$pr was rendered from ${RENDERED_FROM:0:7}, newer than ${RUN_SOURCE:0:7}; left to the run for that commit"
            continue
        fi
        candidate="$(merged_pull_request "$source")" || return 1
        if [[ -z "$candidate" ]]; then
            refuse "$pr" true "its source \`$source\` is not a pull request merged into $SOURCE_BRANCH" || return 1
            continue
        fi
        if ! chart_dir="$(renovate_chart_dir "$candidate" "$source" 2> "$work/reason")"; then
            refuse "$pr" true "#$(jq -r .number <<< "$candidate") is not eligible: $(< "$work/reason")" || return 1
            continue
        fi
        verify "$pr" true "$source" "$candidate" "$chart_dir" || return 1
    done < <(jq -c --arg label "$LABEL" '.[] | select(any(.labels[]; .name == $label))' <<< "$open")
    echo "::endgroup::"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
