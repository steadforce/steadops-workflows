#!/usr/bin/env bash
# Runs the "Select pull requests" step of helm-hydration.yaml against a scratch environment branch and a fake gh, one chart per case.
set -euo pipefail
# Run from a git hook, GIT_DIR and friends would point every git call below at the caller's repository.
while read -r variable; do unset "$variable"; done < <(git rev-parse --local-env-vars)

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
temporary="$(mktemp -d "$root/.select-test.XXXXXX")"
trap 'rm -rf "$temporary"' EXIT
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid

# The step exactly as the workflow runs it.
yq -r '.jobs.hydrate.steps[] | select(.name == "Select pull requests") | .run' "$root/.github/workflows/helm-hydration.yaml" > "$temporary/select.sh"
[[ -s "$temporary/select.sh" ]] || { echo 'No "Select pull requests" step in helm-hydration.yaml' >&2; exit 1; }

charts=(elsewhere samedir extra deep current-same current-changed none-same none-changed)
origin="$temporary/origin.git"
git init --quiet --bare -b main "$origin"
git clone --quiet "$origin" "$temporary/seed" 2> /dev/null
cd "$temporary/seed"
git checkout --quiet --orphan environments/dev

# Writes a chart's manifests on the current branch and commits them.
put() {
    mkdir -p "hydrated-manifests/$1"
    printf '%s\n' "$2" > "hydrated-manifests/$1/deployment.yaml"
    git add -A && git commit --quiet -m "$1: $2"
}
# Opens a pull request branch for a chart off the current environment tip, one commit as create-pull-request keeps it.
open_pr() {
    git checkout --quiet -b "hydration-pull-request/dev-$1-1.0.x"
    put "$1" "$2"
    git push --quiet origin HEAD
    git checkout --quiet environments/dev
}

for chart in "${charts[@]}" other filler; do put "$chart" v1; done
git push --quiet origin environments/dev
# Forked here, the deep pull request ends up further back than the step's fetch depth reaches.
open_pr deep v2
for n in $(seq 1 250); do put filler "$n"; done
open_pr elsewhere v2
open_pr samedir v2
open_pr extra v2
git checkout --quiet hydration-pull-request/dev-extra-1.0.x
printf 'by hand\n' > hydrated-manifests/extra/note.yaml
git add -A && git commit --quiet -m 'extra: a commit of its own'
git push --quiet origin HEAD
git checkout --quiet environments/dev
# The base moves: once in a directory none of the pull requests touch, once in samedir's.
put other v2
put samedir v1-by-hand
open_pr current-same v2
open_pr current-changed v2
git push --quiet origin environments/dev

# The render: v2 for every chart but none-same, which matches what is deployed, and current-changed, which moved on since its pull request.
mkdir -p "$temporary/hydrated"
: > "$temporary/pairs.jsonl"
for chart in "${charts[@]}"; do
    version=v2
    [[ "$chart" != none-same ]] || version=v1
    [[ "$chart" != current-changed ]] || version=v3
    mkdir -p "$temporary/hydrated/hydrated-$chart-dev"
    printf '%s\n' "$version" > "$temporary/hydrated/hydrated-$chart-dev/deployment.yaml"
    jq -cn --arg chart "$chart" '{env: "dev", name: $chart, source: "hydrated-\($chart)-dev", branch: "hydration-pull-request/dev-\($chart)-1.0.x",
        version: "1.0.0", "manifest-dir": "hydrated-manifests/\($chart)", "full-version": "1.0.0", "source-paths": "[]"}' >> "$temporary/pairs.jsonl"
done

# gh pr list answers with the open pull requests; none-same and none-changed have none.
mkdir -p "$temporary/bin"
open_prs="$(for chart in deep elsewhere samedir extra current-same current-changed; do
    jq -cn --arg chart "$chart" '{headRefName: "hydration-pull-request/dev-\($chart)-1.0.x", baseRefName: "environments/dev"}'
done | jq -sc .)"
printf '#!/usr/bin/env bash\n[[ "$1 $2" == "pr list" ]] || { echo "unexpected gh $*" >&2; exit 1; }\nprintf "%%s\\n" %q\n' "$open_prs" > "$temporary/bin/gh"
chmod +x "$temporary/bin/gh"

# The job's own checkout: a repository with origin and none of its history.
git init --quiet -b main "$temporary/checkout"
cd "$temporary/checkout"
git remote add origin "$origin"
PATH="$temporary/bin:$PATH" PAIRS_FILE="$temporary/pairs.jsonl" OUTPUT_ROOT="$temporary/hydrated" \
    RUNNER_TEMP="$temporary" GITHUB_OUTPUT="$temporary/output" bash "$temporary/select.sh" > "$temporary/log"

selected="$(sed -n 's/^pull-requests=//p' "$temporary/output" | jq -r '[.[].name] | sort | join(" ")')"
expected="current-changed deep extra none-changed samedir"
if [[ "$selected" != "$expected" ]]; then
    cat "$temporary/log" >&2
    echo "selected: $selected" >&2
    echo "expected: $expected" >&2
    exit 1
fi
grep -q '^elsewhere/dev: environments/dev moved, but not in hydrated-manifests/elsewhere; the open pull request keeps its base\.$' "$temporary/log"
grep -q '^samedir/dev: environments/dev changed hydrated-manifests/samedir since' "$temporary/log"
grep -q '^extra/dev: the open pull request is not one commit on an earlier environments/dev' "$temporary/log"
grep -q '^deep/dev: the open pull request is not one commit on an earlier environments/dev' "$temporary/log"
echo 'A pull request whose base moved elsewhere keeps its base; one whose directory moved, with a commit of its own or forked beyond the fetch depth is refreshed'
grep -q '^current-same/dev: unchanged against hydration-pull-request/dev-current-same-1.0.x, skipping\.$' "$temporary/log"
grep -q '^none-same/dev: unchanged against environments/dev, skipping\.$' "$temporary/log"
echo 'A render is compared against the open pull request, or the environment branch without one'
