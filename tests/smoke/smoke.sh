#!/usr/bin/env bash
# CPU smoke test for a built Vast worker image. Usage: tests/smoke/smoke.sh <image>
# Vast's control plane is not reachable from CI, so this covers everything that can be checked
# offline:
#   1. The worker picks its Models folder by the worker config's volume_path, or an instance's /workspace,
#      and stops on an invalid config.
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

echo "== Where the worker looks for its models =="
# What the worker will pick as its Models folder, asked of the image without starting the worker.
model_root() {
    # model_root <worker config JSON> [docker run options...]: prints the folder (nothing when there is none).
    # How it was chosen goes to model_root.why, kept apart so that an explanation is never read as the answer.
    local config="$1"
    shift
    docker run --rm "$@" -e SWARMUI_WORKER_CONFIG="$config" --entrypoint /opt/worker/venv/bin/python "$IMAGE" \
        -m swarmui_worker.startup model_root 2> model_root.why || true
    cat model_root.why >> "$LOG"
}
out="$(model_root '{"volume_path":"/data"}' --tmpfs /data/Models)"
echo "$out" >> "$LOG"
[ "$out" = "/data/Models" ] || fail "the worker config's volume_path was not used: '$out'"
out="$(model_root '{"volume_path":"/data/Models"}' --tmpfs /data/Models)"
echo "$out" >> "$LOG"
[ "$out" = "/data/Models" ] || fail "a volume_path that is the Models folder itself was not used as it is: '$out'"
# A configured volume with no Models folder (a new, empty one) is reported, and no other path stands in for it.
out="$(model_root '{"volume_path":"/data"}' --tmpfs /data --tmpfs /workspace/Models)"
echo "$out" >> "$LOG"
[ -z "$out" ] || fail "a configured volume path with no Models folder was replaced by another path: '$out'"
grep -qF "holds no Models folder" model_root.why || fail "a configured volume path with no Models folder was not reported"
# With no volume path, an instance's /workspace volume is searched.
out="$(model_root '{}' --tmpfs /workspace/Models)"
echo "$out" >> "$LOG"
[ "$out" = "/workspace/Models" ] || fail "an instance's /workspace volume was not found: '$out'"

echo "== An invalid worker config stops the worker =="
set +e
out="$(docker run --rm -e SWARM_MODE=instance -e SWARMUI_WORKER_CONFIG='{"unknown":1}' "$IMAGE" 2>&1)"; code=$?
set -e
echo "$out" >> "$LOG"
grep -qF "Invalid configuration: SWARMUI_WORKER_CONFIG" <<< "$out" || fail "an invalid config was not reported"
[ $code -eq 2 ] || fail "the worker carried on with an invalid config (exit $code)"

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
grep -qF "model volume mounts: none" <<< "$out" || fail "a serverless worker would search the host's /workspace for models"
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
