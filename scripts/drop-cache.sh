#!/bin/sh
# Drop every GitHub Actions cache entry whose key exactly matches $1.
#
#   GH_TOKEN=... sh scripts/drop-cache.sh "$CACHE_KEY"
#
# Best-effort cleanup: failures warn and the script still exits 0, so
# callers never fail a build over a cache entry they could not drop.
# An empty key is a no-op (cache-matched-key is empty when a restore
# failed before matching anything; callers that know the exact key
# pass it as the fallback instead).
#
# No --ref on the list: entries saved from another ref (e.g. the
# default branch) are invisible to a --ref-filtered list, so the
# poisoned entry survived every drop attempt. --key is a prefix
# match, so the --jq filter keeps only the exact key.
set -u

key=${1:-}
[ -n "$key" ] || exit 0

ids=$(gh cache list --repo "$GITHUB_REPOSITORY" --key "$key" --limit 100 \
        --json id,key --jq ".[] | select(.key == \"$key\") | .id") || {
    echo "::warning::failed to list cache entries for $key"
    exit 0
}

for id in $ids; do
    gh cache delete "$id" --repo "$GITHUB_REPOSITORY" ||
        echo "::warning::failed to delete cache entry $id ($key)"
done
exit 0
