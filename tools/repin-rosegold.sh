#!/bin/sh
# Re-pins build.zig.zon to a RoseGold commit.
#
# The manual form is fetch, copy the hash out of the output, edit two lines of
# ZON, and hope the URL and hash agree. Doing it by hand is how a pin ends up
# pointing at a commit that predates the thing it was bumped for.
#
#   tools/repin-rosegold.sh            pin to origin/main
#   tools/repin-rosegold.sh <commit>   pin to a specific commit
set -eu
cd "$(dirname "$0")/.."

repo=allen6297/RoseGoldZig
commit=${1:-}

if [ -z "$commit" ]; then
    if [ -d ../RoseGold_Zig ]; then
        # Read from the sibling checkout when there is one: the commit being
        # pinned is almost always the one just pushed from there.
        commit=$(git -C ../RoseGold_Zig rev-parse --short origin/main)
        echo "pinning to origin/main of ../RoseGold_Zig: $commit"
    else
        echo "no commit given and no sibling checkout; pass one explicitly" >&2
        exit 1
    fi
fi

url="https://github.com/$repo/archive/$commit.tar.gz"
echo "fetching $url"
hash=$(zig fetch "$url")
echo "hash $hash"

# Rewritten in place. Both lines change together or neither does, because a
# URL and hash that disagree fail with a message about neither.
tmp=$(mktemp)
sed -e "s|\.url = \"https://github.com/$repo/archive/[^\"]*\"|.url = \"$url\"|" \
    -e "s|\.hash = \"RoseGold_Zig-[^\"]*\"|.hash = \"$hash\"|" \
    build.zig.zon > "$tmp"
mv "$tmp" build.zig.zon

echo
grep -A3 '\.rosegold' build.zig.zon
echo
echo "verify with: zig build test -Drosegold-pinned"
