#!/usr/bin/env bash
# CPU smoke test for a built Vast worker image. Usage: tests/smoke/smoke.sh <image>
# Vast's control plane is not reachable from CI, so this covers everything that can be checked
# offline:
#   1. The entrypoint picks the models by the worker config's volume_path, and stops on an invalid config.
#   2. Instance mode serves the gateway over TLS from /etc/instance.crt and enforces the token.
#   3. Serverless mode refuses to start outside Vast, refuses UNSECURED, and uses the image's own models
#      whatever the host has at /workspace.
#   4. The PyWorker wiring builds inside the image against the pinned vastai SDK.
set -euo pipefail

IMAGE="$1"
LOG=smoke-container.log
: > "$LOG"
WORK="$(mktemp -d)"
NAME="swarmui-vast-smoke-$$"

fail() {
    echo "SMOKE FAIL: $*" >&2
    exit 1
}
cleanup() {
    if docker inspect "$NAME" > /dev/null 2>&1; then
        docker logs "$NAME" >> "$LOG" 2>&1 || true
    fi
    docker rm -f "$NAME" > /dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT

echo "== Worker config in the entrypoint =="
# An unknown mode stops the entrypoint right after it has picked the models.
entrypoint() {
    # entrypoint <worker config JSON> [docker run options...]: the entrypoint's output for that config.
    local config="$1"
    shift
    docker run --rm "$@" -e SWARM_MODE=none -e SWARMUI_WORKER_CONFIG="$config" "$IMAGE" 2>&1 || true
}
out="$(entrypoint '{"volume_path":"/data"}' --tmpfs /data/Models)"
echo "$out" >> "$LOG"
grep -qF "models: /data/Models" <<< "$out" || fail "the entrypoint did not use the config's volume_path"
out="$(entrypoint '{"volume_path":"/data/Models"}' --tmpfs /data/Models)"
echo "$out" >> "$LOG"
grep -qF "models: /data/Models" <<< "$out" || fail "a volume_path that is the Models folder itself was not used as it is"
# A configured path with no models is used and reported. The image must not go and find another one.
out="$(entrypoint '{"volume_path":"/data"}' --tmpfs /data --tmpfs /workspace/Models)"
echo "$out" >> "$LOG"
grep -qF "models: /data" <<< "$out" || fail "a configured volume path with no Models folder was replaced by another path"
grep -qF "holds no Models folder" <<< "$out" || fail "a configured volume path with no Models folder was not reported"
out="$(entrypoint '{}' --tmpfs /workspace/Models)"
echo "$out" >> "$LOG"
grep -qF "models: /workspace/Models" <<< "$out" || fail "an instance's /workspace volume was not searched when no volume path is configured"
out="$(entrypoint '{"unknown":1}')"
echo "$out" >> "$LOG"
grep -qF "Invalid configuration: SWARMUI_WORKER_CONFIG" <<< "$out" || fail "an invalid config was not reported"
grep -qF "starting in" <<< "$out" && fail "the entrypoint carried on with an invalid config"

echo "== Instance mode over TLS =="
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=127.0.0.1" -addext "subjectAltName=IP:127.0.0.1" \
    -keyout "$WORK/instance.key" -out "$WORK/instance.crt" 2> /dev/null
# Like Vast: the key is readable by root only, and the mount is read-only.
chmod 600 "$WORK/instance.key"
chmod 644 "$WORK/instance.crt"
TOKEN="$(head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 48)"
# base64url without padding, as the Cloud Backends extension sends it.
CONFIG="$(printf '{"worker_token":"%s"}' "$TOKEN" | base64 | tr '+/' '-_' | tr -d '=\n')"
docker run -d --name "$NAME" -p 127.0.0.1:17803:7801 -e SWARMUI_WORKER_CONFIG="$CONFIG" \
    -v "$WORK/instance.crt:/etc/instance.crt:ro" -v "$WORK/instance.key:/etc/instance.key:ro" "$IMAGE" > /dev/null
for _ in $(seq 1 180); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --cacert "$WORK/instance.crt" -X POST \
        -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -d '{}' https://127.0.0.1:17803/API/GetNewSession || true)"
    [ "$code" = "200" ] && break
    sleep 5
done
[ "$code" = "200" ] || fail "instance-mode SwarmUI never answered over TLS (HTTP $code)"
code="$(curl -s -o /dev/null -w '%{http_code}' --cacert "$WORK/instance.crt" -X POST -H 'Content-Type: application/json' -d '{}' https://127.0.0.1:17803/API/GetNewSession)"
[ "$code" = "401" ] || fail "instance mode accepted a request without the token (HTTP $code)"
code="$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' -d '{}' http://127.0.0.1:17803/API/GetNewSession || true)"
[ "$code" != "200" ] || fail "gateway answered over plain HTTP while TLS was configured"
# Read in full first: with pipefail, grep -q stopping at a match would fail the pipe and hide the leak.
logs="$(docker logs "$NAME" 2>&1)"
grep -qF -e "$TOKEN" -e "$CONFIG" <<< "$logs" && fail "worker token appears in container logs"
docker rm -f "$NAME" > /dev/null

echo "== Serverless refusals =="
set +e
out="$(docker run --rm -e SWARM_MODE=serverless "$IMAGE" 2>&1)"; code=$?
echo "$out" >> "$LOG"
[ $code -ne 0 ] && echo "$out" | grep -q "without TLS" || fail "serverless mode started without TLS (exit $code)"
# Writable, like on Vast, so the entrypoint can grant the PyWorker access to the key.
TLS_MOUNTS=(-v "$WORK/instance.crt:/etc/instance.crt" -v "$WORK/instance.key:/etc/instance.key")
# The host has models at /workspace here. Vast Serverless cannot attach a volume, so they are not this worker's.
out="$(docker run --rm "${TLS_MOUNTS[@]}" --tmpfs /workspace/Models -e SWARM_MODE=serverless "$IMAGE" 2>&1)"; code=$?
echo "$out" >> "$LOG"
[ $code -eq 2 ] || fail "serverless mode started without Vast's environment"
grep -qF "models: <baked into image>" <<< "$out" || fail "a serverless worker took its models from the host's /workspace"
docker run --rm "${TLS_MOUNTS[@]}" -e SWARM_MODE=serverless -e UNSECURED=true -e PUBLIC_IPADDR=1.2.3.4 -e WORKER_PORT=8000 \
    -e VAST_TCP_PORT_8000=40000 -e VAST_TCP_PORT_7801=40001 -e CONTAINER_ID=1 -e REPORT_ADDR=http://127.0.0.1:1 "$IMAGE" >> "$LOG" 2>&1
[ $? -eq 2 ] || fail "serverless mode started with UNSECURED=true"
set -e

echo "== PyWorker wiring =="
docker run --rm -e PUBLIC_IPADDR=1.2.3.4 -e WORKER_PORT=8000 -e VAST_TCP_PORT_8000=40000 -e VAST_TCP_PORT_7801=40001 -e CONTAINER_ID=1 \
    -e REPORT_ADDR=http://127.0.0.1:1 --entrypoint /opt/worker/venv/bin/python "$IMAGE" -c '
import asyncio, worker
from swarmui_worker.config import WorkerConfig
async def main():
    w, ctrl, sup = worker.build(WorkerConfig.from_env())
    assert sorted(r.path for r in w.routes) == ["/bench", "/lease"], w.routes
    assert w.backend.max_sessions == 1
    assert w.backend.benchmark_handler.endpoint == "/bench"
    assert isinstance(w.backend.sessions, dict)
    # /session/create must be the signature-checking wrapper, not the SDK default.
    assert w.backend.session_create_handler.__name__ == "create", w.backend.session_create_handler
    assert ctrl._public_url == "https://1.2.3.4:40001" or ctrl._public_url == "http://1.2.3.4:40001", ctrl._public_url
    print("WIRING OK")
asyncio.run(main())
' 2>&1 | tee -a "$LOG" | grep -q "WIRING OK" || fail "PyWorker wiring check failed"

echo "SMOKE PASS"
