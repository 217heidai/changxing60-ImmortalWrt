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
# match, so the jq filter keeps only the exact key. The key reaches
# jq via --arg, never interpolated into the filter: a key containing
# a quote broke (or rewrote) the old --jq string.
set -u

# More than one argument is a caller bug, not a best-effort failure:
# silently dropping only $1 hid it.
if [ $# -gt 1 ]; then
    echo "usage: drop-cache.sh [cache-key]" >&2
    exit 2
fi
key=${1:-}
[ -n "$key" ] || exit 0
# ${...:-} throughout: under set -u an unset GITHUB_REPOSITORY killed
# the script nonzero, breaking the best-effort contract above.
repo=${GITHUB_REPOSITORY:-}
if [ -z "$repo" ]; then
    echo "::warning::GITHUB_REPOSITORY is empty; not dropping cache entry $key"
    exit 0
fi

# limit 1000 (gh maximum page): at 100 a prefix with many entries
# could push the exact-key entry past the page and the drop silently
# did nothing.
list=$(gh cache list --repo "$repo" --key "$key" --limit 1000 --json id,key) || {
    echo "::warning::failed to list cache entries for $key"
    exit 0
}
ids=$(printf '%s' "$list" | jq -r --arg key "$key" '.[] | select(.key == $key) | .id') || {
    echo "::warning::failed to parse cache list for $key"
    exit 0
}

count=$(printf '%s' "$list" | jq 'length') || count=0
if [ "$count" -ge 1000 ]; then
    echo "::warning::cache list for $key hit the 1000-entry limit; exact-key entries may be truncated"
fi
for id in $ids; do
    gh cache delete "$id" --repo "$repo" ||
        echo "::warning::failed to delete cache entry $id ($key)"
done
exit 0
