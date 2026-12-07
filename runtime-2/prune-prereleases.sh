#!/usr/bin/env bash
# Delete apisix-runtime 2.x pre-releases published more than KEEP_DAYS
# (default 30) days ago, so that pre-releases are kept for about a month.
# .github/workflows/release-apisix-runtime.yml runs it after a 2.x release
# is published.
#
# Never deleted:
#   - a release that is not marked as a pre-release, or whose version has no
#     pre-release suffix such as -alpha.1 (2.0.0 itself is never deleted);
#   - the newest 2.x pre-release;
#   - the version that apache/apisix pins on apisix-v4-dev in ci/runtime.lock,
#     so that its CI keeps working until the lock file moves on.
# If the pinned version cannot be read, nothing is deleted.
#
# Only the GitHub release and its assets are deleted. The git tag stays, so
# every pre-release can still be rebuilt from source.
#
# Usage: prune-prereleases.sh [--dry-run]
# Environment: GH_TOKEN, GITHUB_REPOSITORY (default api7/apisix-build-tools),
# KEEP_DAYS (default 30), RUNTIME_LOCK_URL (default: ci/runtime.lock on
# apache/apisix apisix-v4-dev).

set -euo pipefail

repo=${GITHUB_REPOSITORY:-api7/apisix-build-tools}
keep_days=${KEEP_DAYS:-30}
lock_url=${RUNTIME_LOCK_URL:-https://raw.githubusercontent.com/apache/apisix/apisix-v4-dev/ci/runtime.lock}

dry_run=0
case "${1:-}" in
    "") ;;
    --dry-run) dry_run=1 ;;
    *) echo "usage: $0 [--dry-run]" >&2; exit 2 ;;
esac

if ! lock=$(curl -fsSL --retry 3 "$lock_url"); then
    echo "cannot download $lock_url; deleting nothing" >&2
    exit 1
fi
pinned=$(printf '%s\n' "$lock" | sed -n 's/^APISIX_RUNTIME_2_VERSION=//p' | head -n 1)
if [[ -z "$pinned" ]]; then
    echo "no APISIX_RUNTIME_2_VERSION in $lock_url; deleting nothing" >&2
    exit 1
fi
pinned_tag="apisix-runtime/$pinned"

# Published (not draft) 2.x pre-releases: tag and publish time, one per line.
releases=$(gh api --paginate "repos/$repo/releases?per_page=100" | jq -r '
    .[]
    | select((.draft | not) and .prerelease)
    | select(.tag_name | test("^apisix-runtime/2\\.[0-9]+\\.[0-9]+-"))
    | [.tag_name, .published_at] | @tsv')
if [[ -z "$releases" ]]; then
    echo "no 2.x pre-releases"
    exit 0
fi

newest=$(printf '%s\n' "$releases" | sort -t $'\t' -k 2,2r | head -n 1 | cut -f 1)
cutoff=$(date -u -d "$keep_days days ago" +%s)

while IFS=$'\t' read -r tag published; do
    if [[ "$tag" == "$newest" ]]; then
        echo "keep $tag: the newest 2.x pre-release"
    elif [[ "$tag" == "$pinned_tag" ]]; then
        echo "keep $tag: pinned by apache/apisix apisix-v4-dev"
    elif (( $(date -u -d "$published" +%s) >= cutoff )); then
        echo "keep $tag: published $published"
    elif (( dry_run )); then
        echo "would delete $tag: published $published"
    else
        gh release delete "$tag" --repo "$repo" --yes
        echo "deleted $tag: published $published"
    fi
done <<< "$releases"
