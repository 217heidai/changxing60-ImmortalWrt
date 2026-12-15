#!/bin/sh
# Drop a superseded cache entry after its replacement was saved.
#
#   GH_TOKEN=... CACHE_KEY=<old> SAVED_KEY=<new> CURRENT_REF=<ref> \
#       sh scripts/drop-superseded.sh
#
# Best-effort: any doubt keeps the old entry and exits 0. A successful
# save step is not proof the new entry exists (key collision or quota
# refusal only warns), so confirm the new exact key on this ref first.
# Cross-ref guard: this ref's save does not supersede another ref's
# entry (that ref cannot see this ref's cache), so drop only when
# every entry for the old key is on this ref. Deletion is by the ids
# captured in that same list -- re-listing by key (drop-cache.sh)
# could delete another ref's entry created between the two lists.
set -u

old_key=${CACHE_KEY:-}
saved_key=${SAVED_KEY:-}
ref=${CURRENT_REF:-}
repo=${GITHUB_REPOSITORY:-}
if [ -z "$old_key" ] || [ -z "$saved_key" ] || [ -z "$ref" ] || [ -z "$repo" ]; then
    echo "::warning::drop-superseded: missing CACHE_KEY/SAVED_KEY/CURRENT_REF/GITHUB_REPOSITORY; keeping cache entries"
    exit 0
fi
[ "$old_key" != "$saved_key" ] || exit 0

if ! saved=$(gh cache list --repo "$repo" --key "$saved_key" --limit 1000 --json key,ref); then
    echo "::warning::could not list cache entries to confirm $saved_key; keeping superseded cache entry $old_key"
    exit 0
fi
if ! printf '%s' "$saved" | jq -e --arg key "$saved_key" --arg ref "$ref" \
    'length < 1000 and any(.[]; .key == $key and .ref == $ref)' >/dev/null; then
    echo "::warning::new cache entry $saved_key not confirmed on $ref; keeping superseded entry $old_key"
    exit 0
fi
if ! old=$(gh cache list --repo "$repo" --key "$old_key" --limit 1000 --json id,key,ref); then
    echo "::warning::could not list cache entries for $old_key; keeping superseded cache entry"
    exit 0
fi
if ! printf '%s' "$old" | jq -e --arg key "$old_key" --arg ref "$ref" \
    'length < 1000 and any(.[]; .key == $key) and all(.[]; .key != $key or .ref == $ref)' >/dev/null; then
    echo "::warning::superseded cache entry $old_key is absent, unconfirmed or also held by another ref; not dropping it"
    exit 0
fi
ids=$(printf '%s' "$old" | jq -r --arg key "$old_key" --arg ref "$ref" \
    '.[] | select(.key == $key and .ref == $ref) | .id') || exit 0
echo "::warning::dropping superseded cache entry $old_key"
for id in $ids; do
    gh cache delete "$id" --repo "$repo" ||
        echo "::warning::failed to delete cache entry $id ($old_key)"
done
exit 0
