# syntax=docker/dockerfile:1.7
#
# Hartsy SwarmUI worker for Vast.ai (Serverless and Instances).
# Everything provider-neutral comes from SwarmUI-Worker-Base; this image adds Vast's PyWorker SDK
# and the lease controller.
#
# Vast Serverless cannot attach a volume, so a serverless image needs its models baked in on top of this
# one: see scripts/bake_dockerfile.sh and the README.

ARG BASE_IMAGE=kalebbroo/swarmui-worker-base
ARG BASE_VERSION=1.0.0
ARG BACKEND=hartsyinference
# The base image to build on. The default is the release named above. CI passes this whole, by digest,
# so the image is built on exactly the base that was tested.
ARG BASE=${BASE_IMAGE}:${BASE_VERSION}-${BACKEND}
FROM ${BASE}

ARG VERSION=dev
ARG REVISION=unknown
ARG BASE
# ai.hartsy.swarmui.user is the user this image ends as, which an image built on top of it has to restore.
LABEL org.opencontainers.image.title="swarmui-worker-vast" \
      org.opencontainers.image.description="Hartsy SwarmUI worker for Vast.ai Serverless and Instances" \
      org.opencontainers.image.vendor="Hartsy" \
      org.opencontainers.image.url="https://hartsy.ai" \
      org.opencontainers.image.source="https://github.com/HartsyAI/Vast-Worker-SwarmUI" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${REVISION}" \
      ai.hartsy.swarmui.provider="vast" \
      ai.hartsy.swarmui.user="root"

# Vast's SDK goes into the worker's venv, held to a lock file like the rest of it (locks/vast.txt is the
# whole venv: the base image's packages and the SDK's).
COPY --chown=swarm:swarm requirements.txt /opt/worker/requirements.txt
COPY --chown=swarm:swarm locks/vast.txt /build/locks/vast.txt
RUN PIP_CONSTRAINT=/build/locks/vast.txt /opt/worker/venv/bin/pip install --no-cache-dir -r /opt/worker/requirements.txt

COPY --chown=swarm:swarm src/worker.py src/lease_controller.py /opt/worker/
COPY --chown=swarm:swarm scripts/entrypoint.sh /opt/worker/entrypoint.sh
# SWARMUI_VOLUME_MOUNTS: where an instance's volume is mounted. The worker looks for its models there when the worker
# config names no volume path. The entrypoint clears it on serverless workers, which have no volume.
ENV PYTHONPATH=/opt/worker/lib:/opt/worker \
    SWARMUI_VOLUME_MOUNTS=/workspace

# Adds this image's layer to the build manifest the base image started (/opt/worker/build-manifest.json).
RUN /opt/worker/venv/bin/python /build/write_manifest.py --provider vast --version "$VERSION" --revision "$REVISION" \
      --set "base_image=$BASE"

# The entrypoint starts as root only to hand Vast's TLS key to the worker, then drops to `swarm`.
USER root

# 7801: the SwarmUI gateway. WORKER_PORT (set on the template, e.g. 8000): the PyWorker.
EXPOSE 7801 8000
ENTRYPOINT ["/usr/bin/tini", "--", "/bin/bash", "/opt/worker/entrypoint.sh"]
