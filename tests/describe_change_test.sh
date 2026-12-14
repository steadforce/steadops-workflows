#!/usr/bin/env bash
# Runs the "Describe the change" step of helm-hydration.yaml against scratch environment branches whose last hydration commit was merged in different ways.
set -euo pipefail
# Run from a git hook, GIT_DIR and friends would point every git call below at the caller's repository.
while read -r variable; do unset "$variable"; done < <(git rev-parse --local-env-vars)

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
temporary="$(mktemp -d "$root/.describe-test.XXXXXX")"
trap 'rm -rf "$temporary"' EXIT
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

# The step exactly as the workflow runs it.
yq -r '.jobs.create-pull-request.steps[] | select(.id == "describe") | .run' "$root/.github/workflows/helm-hydration.yaml" > "$temporary/describe.sh"
[[ -s "$temporary/describe.sh" ]] || { echo 'No "Describe the change" step in helm-hydration.yaml' >&2; exit 1; }

origin="$temporary/origin.git"
git init --quiet --bare -b main "$origin"
git clone --quiet "$origin" "$temporary/seed" 2> /dev/null
cd "$temporary/seed"

# The source branch: the deployed render's commit, then a change to the chart.
mkdir -p charts/demo
printf 'name: demo\n' > charts/demo/Chart.yaml
git add -A && git commit --quiet -m 'Add demo'
deployed="$(git rev-parse HEAD)"
printf 'setting: changed\n' > charts/demo/values.yaml
git add -A && git commit --quiet -m 'Change demo'
source_sha="$(git rev-parse HEAD)"
git push --quiet origin main

# One environment branch per way the last hydration commit reached it.
trailers="Hydrated-From: $deployed"$'\n'"Chart-Version: 1.0.0"
declare -A messages=(
    [merged]="Hydrate demo 1.0.0 for dev"$'\n\n'"$trailers"
    [squashed]="Hydrate demo 1.0.0 for dev (#7)"$'\n\n'"$trailers"$'\n\n'"Co-authored-by: deploy[bot] <deploy@example.invalid>"
    [unrecorded]="Hydrate demo by hand"
)
for branch in "${!messages[@]}"; do
    git checkout --quiet --orphan "environments/$branch"
    git rm -r --quiet --cached . && rm -rf charts
    mkdir -p hydrated-manifests/demo
    printf 'version: 1.0.0\n' > hydrated-manifests/demo/config.yaml
    git add -A && git commit --quiet -m "${messages[$branch]}"
    git push --quiet origin "environments/$branch"
    rm -rf hydrated-manifests
done

# No pull request holds the change, so it is listed by its commit.
mkdir -p "$temporary/bin"
printf '#!/usr/bin/env bash\n[[ "$1 $2" == "api repos/example/platform/commits/'"$source_sha"'/pulls" ]] || { echo "unexpected gh $*" >&2; exit 1; }\necho\n' > "$temporary/bin/gh"
chmod +x "$temporary/bin/gh"

# Runs the step in a checkout of the environment branch, as the job does, and prints its outputs.
describe() {
    local branch="$1" version="$2"
    rm -rf "$temporary/checkout"
    git clone --quiet --branch "environments/$branch" --filter=blob:none "$origin" "$temporary/checkout" 2> /dev/null
    : > "$temporary/output"
    (cd "$temporary/checkout" && PATH="$temporary/bin:$PATH" GITHUB_SERVER_URL=https://github.example GITHUB_REPOSITORY=example/platform \
        GITHUB_OUTPUT="$temporary/output" CHART=demo ENVIRONMENT=dev MANIFEST_DIR=hydrated-manifests/demo FULL_VERSION="$version" \
        SOURCE_PATHS=charts/demo SOURCE_SHA="$source_sha" bash -e "$temporary/describe.sh" > "$temporary/log" 2>&1) \
        || { cat "$temporary/log" >&2; return 1; }
}
expect() {
    grep -qF -- "$1" "$temporary/output" || { cat "$temporary/output" "$temporary/log" >&2; echo "missing: $1" >&2; exit 1; }
}

for branch in merged squashed; do
    describe "$branch" 1.0.0
    expect 'cause=change'
    expect "The environment branch holds the render of [\`${deployed:0:7}\`]"
    expect "Change demo"
    describe "$branch" 1.1.0
    expect 'cause=version'
    expect 'title=💧 [dev] demo 1.0.0 → 1.1.0'
done
echo 'The deployed render is read from a merged and from a squashed hydration commit'

describe unrecorded 1.0.0
expect 'cause=unknown'
expect 'The environment branch records no render of this chart from an earlier commit'
echo 'A hydration commit without Hydrated-From leaves the change unknown'
