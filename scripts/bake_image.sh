#!/usr/bin/env bash
# Bakes a model list onto a worker image and checks the result, without pushing it.
#   scripts/bake_image.sh <image to bake onto> <bake list name> <tag for the result>
#   scripts/bake_image.sh kalebbroo/swarmui-worker-vast@sha256:... krea2-turbo swarmui-worker-vast:baked
#
# The image is baked onto by digest: a tag given here is resolved first, so the build, the manifest and
# anything said about the result all name one exact image, whatever the tag points at a minute later.
#
# The checks need no GPU: every file in the list is in the image and is not empty (its checksum was
# verified while it was downloaded), the image still says what it was built from, and the worker will
# use the image's own models.
set -euo pipefail

from="${1:?image to bake onto}"
bake="${2:?bake list name}"
tag="${3:?tag for the result}"
list="bake/$bake.txt"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

[ -f "$list" ] || { echo "No bake list $list" >&2; exit 1; }

docker pull "$from"
if [[ "$from" != *@sha256:* ]]; then
    resolved="$(docker inspect -f '{{ index .RepoDigests 0 }}' "$from")"
    echo "Baking onto $from, which is $resolved"
    from="$resolved"
fi

"$here/bake_dockerfile.sh" "$list" "$from" > Dockerfile.bake
cat Dockerfile.bake
docker build -f Dockerfile.bake -t "$tag" .
docker image ls "$tag"
df -h /

echo "== Baked files =="
while read -r dest _ _ || [ -n "$dest" ]; do
    case "$dest" in ''|'#'*) continue ;; esac
    docker run --rm --entrypoint /bin/sh "$tag" -c 'test -s "$1" && ls -l "$1"' sh "/opt/swarmui/Models/$dest" \
        || { echo "$dest is missing from the baked image, or empty" >&2; exit 1; }
done < "$list"

echo "== Build manifest =="
docker run --rm --entrypoint cat "$tag" /opt/worker/build-manifest.json > baked-manifest.json
BAKE="$bake" FROM="$from" python3 - << 'EOF'
import json, os
manifest = json.load(open("baked-manifest.json"))
facts = manifest["facts"]
assert facts.get("bake") == os.environ["BAKE"] and facts.get("baked_onto") == os.environ["FROM"], facts
assert manifest["provider"] == "vast" and len(manifest["layers"]) >= 3, manifest["layers"]
print("manifest ok:", facts)
EOF

echo "== Models the worker will use =="
# With no volume, the worker's search for a Models folder must come up empty, which leaves the image's own in use.
# The folder is printed on stdout and the explanation on stderr; only the folder is the answer.
out="$(docker run --rm --entrypoint /opt/worker/venv/bin/python "$tag" -m swarmui_worker.startup model_root)"
[ -z "$out" ] || { echo "the baked image would take its models from '$out', not from itself" >&2; exit 1; }

echo "BAKE OK: $tag (onto $from)"
