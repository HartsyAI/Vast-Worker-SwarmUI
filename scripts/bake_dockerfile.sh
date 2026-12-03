#!/usr/bin/env bash
# Prints a Dockerfile that adds the models in a bake list to a published worker image, one layer per model, so a
# client can pull them in parallel. Each file is checked against its sha256 at build time.
#   scripts/bake_dockerfile.sh bake/krea2-turbo.txt kalebbroo/swarmui-worker-vast:1.0.0-hartsyinference > Dockerfile.bake
#   docker build -f Dockerfile.bake -t you/swarmui-worker-vast:1.0.0-hartsyinference-krea2-turbo .
# The baked image's build manifest (/opt/worker/build-manifest.json) gains a layer naming the bake list.
set -euo pipefail
list="$1"
from="$2"
echo "FROM $from"
echo "USER swarm"
count=0
while read -r dest sha url || [ -n "$dest" ]; do
    dest="${dest%$'\r'}"  # a blank line in a list with Windows line endings is a lone CR
    case "$dest" in ''|'#'*) continue ;; esac
    url="${url%$'\r'}"  # a list saved with Windows line endings
    # The line is written into a double-quoted RUN, so what may appear in it is limited to plain characters.
    if ! [[ "$url" =~ ^https://[A-Za-z0-9._~/%?=\&+:@-]+$ ]] || ! [[ "$sha" =~ ^[0-9a-f]{64}$ ]]         || ! [[ "$dest" =~ ^[A-Za-z0-9._/-]+$ ]] || [[ "$dest" == /* || "$dest" == *..* ]]; then
        echo "Bad line in $list: $dest $sha $url" >&2
        exit 1
    fi
    path="/opt/swarmui/Models/$dest"
    echo "RUN mkdir -p \"$(dirname "$path")\" \\"
    echo " && curl -fL --retry 5 --retry-delay 10 -o \"$path\" \"$url\" \\"
    echo " && echo \"$sha  $path\" | sha256sum -c -"
    count=$((count + 1))
done < "$list"
if [ "$count" = 0 ]; then
    echo "$list lists no models" >&2
    exit 1
fi
name="$(basename "$list" .txt)"
if ! [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || ! [[ "$from" =~ ^[A-Za-z0-9][A-Za-z0-9._/:@-]*$ ]]; then
    echo "Bad bake list name '$name' or image '$from'" >&2
    exit 1
fi
echo "RUN /opt/worker/venv/bin/python /build/write_manifest.py --provider vast --set \"bake=$name\" --set \"baked_onto=$from\""
# The worker's entrypoint starts as root (see Dockerfile).
echo "USER root"
