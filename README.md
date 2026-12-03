# SwarmUI Worker for Vast.ai

Run [SwarmUI](https://github.com/mcmonkeyprojects/SwarmUI) generations on Vast.ai GPUs, on demand. This image is the Vast.ai worker used by the [Cloud Backends](https://github.com/HartsyAI/SwarmUI-CloudBackends) SwarmUI extension. The extension opens workers when you generate, sends generations straight to them, and lets them go when idle. Under load, Vast's autoscaler adds workers.

It is built on [SwarmUI-Worker-Base](https://github.com/HartsyAI/SwarmUI-Worker-Base), which provides SwarmUI, the generation backend, an authenticated gateway, and clean per-lease state. This repo adds Vast's official PyWorker and a small lease controller.

## Images

`kalebbroo/swarmui-worker-vast:<version>-<backend>` on Docker Hub. The backend is `hartsyinference` (recommended for Vast: a small image and a fast cold start) or `comfyui`. Pin a release version in production: a release is never rebuilt or replaced. `edge-<backend>` tracks `main`, `pr-<number>-<backend>` is a pull request's build and `rc-<version>-<backend>` is a release candidate; those three move, and are not for production.

**Extensions and custom nodes.** These images hold SwarmUI and one backend, with no SwarmUI extensions or ComfyUI custom nodes of your own. A worker ignores the settings of an extension it does not have, so the image generates without them and says nothing.

**Vast Serverless cannot attach a volume, so a serverless worker needs its model inside the image.** Ready-made images with a model baked in:

| Image | Model | Notes |
|---|---|---|
| `kalebbroo/swarmui-worker-vast:<version>-hartsyinference-krea2-turbo` | [Krea 2 Turbo](https://hartsy.ai/Home?type=models&id=d3ff7c46-7f17-48db-bf1e-14fb613872ba) (fp8) with its Qwen3-VL 4B text encoder and Qwen-Image VAE | 8 steps, CFG 1, 1024x1024. About 18 GB of models: use a GPU with 24 GB VRAM and a 60 GB container disk. |

That image is baked by CI onto the hartsyinference image of the same build, by digest, so it is always the same worker with the model added. CI does this on every push to `main` (`edge-hartsyinference-krea2-turbo`) and for a release candidate (`rc-<version>-hartsyinference-krea2-turbo`), never for a pull request, and only when the images were pushed. A release promotes it as `<version>-hartsyinference-krea2-turbo` and `<major>.<minor>-hartsyinference-krea2-turbo`. Only the hartsyinference image has a baked variant.

To bake other models, add a list to `bake/` (one `<path under Models>  <sha256>  <url>` line per file, separated by whitespace; blank lines and lines starting with `#` are skipped), named for what it holds, for example `bake/mymodel.txt`. The URL must be `https://` with plain characters, the sha256 64 lowercase hex characters, and the path only letters, digits, `.`, `_`, `-` and `/`, with no leading `/` and no `..`. Then, on any computer with Docker:

```bash
bash scripts/bake_image.sh kalebbroo/swarmui-worker-vast:1.0.0-hartsyinference mymodel <your-dockerhub-user>/swarmui-worker-vast:1.0.0-hartsyinference-mymodel
docker push <your-dockerhub-user>/swarmui-worker-vast:1.0.0-hartsyinference-mymodel
```

It downloads each file, checks it against its sha256, and checks the finished image. The **Bake models** workflow (inputs `from_image`, `bake` and `tag`) does the same in CI without a local Docker, but it pushes only to `kalebbroo/swarmui-worker-vast` and only when the repository variable `PUBLISH_IMAGES` is `true`, so it is for this repo's maintainers; use the script to publish under your own account. It refuses a tag that starts with a digit, `edge-`, `rc-` or `pr-`: those are for CI and the Release workflow. Keep the backend in the tag, as above: the image is only as good as the worker it was baked onto.

On an instance, a volume with a Models folder is used in place of the baked models: SwarmUI reads one model root, and the worker logs how many baked files the volume hid. A volume with no Models folder (a new, empty one) leaves the baked models in use.

Model URLs are recorded in the image's build history, so never bake from a URL that carries a secret (such as a presigned link).

For Vast Instances (rented machines), the published image works as is: attach a volume with your models.

## How it works

- **Sessions hold workers.** The client opens a Vast **session** on a worker. That's Vast's own mechanism: the session counts as the worker's load, and the SDK closes it when its lifetime runs out. Each worker takes one session. An open session reads as a fully used worker, so the next session goes to another worker, or makes Vast recruit one.
- **A lease rides on the session.** Calling `/lease` with the session returns the worker's HTTPS address and an access token for SwarmUI. When the session ends (the client lets it expire, or ends it), the token is revoked at once and Vast scales the worker down.
- **Security:**
  - SwarmUI never listens on a public port.
  - The gateway and the PyWorker both serve TLS with a certificate the worker requests from Vast at startup (signed by Vast's root CA), as Vast's own images do.
  - Every `/session/create` and `/lease` request must carry Vast's signed routing grant. The worker refuses to start if signature checks are disabled (`UNSECURED`).
  - A session's cost is fixed at one full worker, and its lifetime is capped at one hour per renewal, whatever the request asks for.
- **A crashed client costs at most one session lifetime.** Nothing keeps a worker alive except a client that keeps renewing.

## Serverless setup

1. **Image:** a baked image from the table above, or your own (see above). A serverless worker uses only the models inside its image.
2. **Template** ([Templates, New](https://cloud.vast.ai/templates/)):

   | Setting | Value |
   |---|---|
   | Image | your image from step 1 |
   | Launch mode | Docker ENTRYPOINT |
   | Docker options | `-p 7801:7801 -p 8000:8000 -e WORKER_PORT=8000` |
   | Container disk | well above the image's unpacked size: 60 GB for the Krea 2 Turbo image. Vast's 8 GB default is too small, and an undersized disk fails without naming the cause. |

3. **Endpoint** ([Serverless](https://cloud.vast.ai/serverless/)):

   | Setting | Value | Why |
   |---|---|---|
   | Min workers | `0` | Otherwise Vast keeps that many loaded, stopped workers, which bill for storage. |
   | Min load | `0` | Any value above 0 keeps a worker active, so the endpoint never scales to zero. |
   | Inactivity timeout | e.g. `300` | Lets the endpoint scale to zero after this many idle seconds. |
   | Max workers | the most workers you want running at once | |
   | Target utilization | `0.9` (the default) | |

4. **Workergroup:** add one to the endpoint using the template, with a GPU filter of 16 GB VRAM or more. For the HartsyInference backend also require CUDA 13.0 or newer (`cuda_max_good >= 13.0`): its GPU kernels need a CUDA 13 driver.
5. **Cloud Backends:** in SwarmUI, add a **Cloud Backends** backend, enable Vast.ai Serverless, and enter the endpoint name. Put your Vast API key in User Settings.

## Instance setup

The Cloud Backends extension rents, starts, and stops Vast instances for you (Vast.ai Instances section of the card), and sets the instance's token.

To run one by hand: rent an instance with this image in entrypoint mode (runtype `args`; the default SSH mode replaces the image's entrypoint) on a host with plenty of direct ports, expose port 7801, set the environment variable `SWARMUI_WORKER_CONFIG` to `{"worker_token": "<token>"}` (base64url-encode the JSON if Vast does not pass the quotes through), where the token is a random value of at least 32 characters, and attach a volume with your models at `/workspace`. The gateway serves HTTPS with the instance's Vast certificate, which the worker requests from Vast when `/etc/instance.crt` is missing. If it cannot get one, an instance logs "Could not get a TLS certificate" and serves plain HTTP, so the token would cross the network unencrypted: check the log. A serverless worker refuses to start without one. Clients must trust [Vast's root certificate](https://console.vast.ai/static/jvastai_root.cer).

Every request needs the `Authorization: Bearer <token>` header, so opening the instance address in a browser gets `401`; that is intended. For debugging only, set `SWARMUI_WORKER_ALLOW_URL_LOGIN=1` and open `/Text2Image?worker_token=<token>` once to set a cookie. Files SwarmUI downloads on an instance (including a model's companion files, fetched the first time it is used) go to the worker's temporary model tree, not the volume, and are gone when the instance is deleted; on Serverless they land in the container and are lost the same way.

## Configuration

| Variable | Default | Meaning |
|---|---|---|
| `WORKER_PORT` | *(template)* | The PyWorker's port. Required for serverless. |
| `SWARMUI_WORKER_CONFIG` | *(none)* | The [worker config](https://github.com/HartsyAI/SwarmUI-Worker-Base#worker-config), one JSON object: `worker_token`, `public_port` and `volume_path`. Instances need a `worker_token`. Serverless refuses one, because each lease gets its own token. With a `volume_path`, only that path is searched for models (it can be the Models folder itself). If it holds no Models folder, the worker says so and uses the models in its image; it never uses another path instead. Without one, an instance looks for its volume at `/workspace`, and a serverless worker uses the models baked into its image. |
| `SWARMUI_MODEL_ROOT` | the image's models, or `Models` on an instance's volume | The Models folder to use, exactly as given. Set it only to override the detection. SwarmUI reads one model root: with a volume in use, models baked into the image are not visible, and the worker logs how many it hid. |
| `SWARMUI_WORKER_ALLOW_URL_LOGIN` | `false` | Allow a one-time browser login with `?worker_token=...`. For debugging only. |
| `LEASE_CONTROL_PORT` | `18000` | Internal: the loopback port of the lease controller. Leave it alone. |
| `SWARM_MODE` | `auto` | `serverless` or `instance`. Detected from `REPORT_ADDR`, which Vast sets only for serverless workers. |

The base image's full list is in the [SwarmUI-Worker-Base README](https://github.com/HartsyAI/SwarmUI-Worker-Base#configuration). Its idle and lease-length settings do nothing here (the idle value is only passed back in the `/lease` reply as `idle_seconds`). On Vast Serverless the session's lifetime decides when a worker is released. An instance runs until it is stopped: nothing in the image shuts it down when idle (the Cloud Backends extension stops the instances it starts).

## Protocol

The Cloud Backends extension is the intended client. For reference, with Vast's `vastai` client SDK:

1. `start_endpoint_session(endpoint, cost=100, lifetime=<idle seconds>, on_close_route="/lease/end")`
2. `POST /lease` through the session, with payload `{"session_id": <id>}`. It returns `{"success": true, "public_url", "token", "worker_id", "protocol": 2, "idle_seconds", "models": {...}, "backends": {...}}`. `models` and `backends` say what the worker can do, in the [same shape from every provider's worker](https://github.com/HartsyAI/SwarmUI-Worker-Base#building-a-provider-image): where the models come from and how many there are, and whether the backends are `running`, still `loading` or `unknown`. A worker whose backend failed to start refuses to open a lease: HTTP 503 with `{"success": false, "error_id": "backend_failed", "error": ...}`, carrying SwarmUI's own error where there is one (a GPU driver the backend cannot use, for example), or ". The worker's log has the reason." when there is none; a SwarmUI with no backend says so. An errored reading is checked once more after 2 seconds first, and a lease that is already open is never taken away over a backend state, so a renewal's reply can show `errored`. Other errors: `session_required` (HTTP 422, no `session_id`) and `session_unknown` (HTTP 410, the session is not held). A new session while another's lease is open closes the previous lease, and calling `/lease` again with the same session returns the same token.
3. Use SwarmUI at `public_url` with `Authorization: Bearer <token>`.
4. While in use, renew by repeating step 2, but only when the session's remaining time is below about half a lifetime (read it with `/session/get`; the extension renews below half a lifetime plus 15 seconds). Each call *adds* a full lifetime, so renewing on a timer would keep the worker alive long after you stop.
5. Stop renewing, or call `/session/end`, to release the worker.

## Development

```bash
git clone https://github.com/HartsyAI/SwarmUI-Worker-Base ../SwarmUI-Worker-Base
PYTHONPATH=../SwarmUI-Worker-Base/src python -m pytest tests
# On the released base image:
docker build --build-arg BACKEND=hartsyinference -t swarmui-worker-vast:local .
# On unreleased base changes instead:
docker build --build-arg BACKEND=hartsyinference -t swarmui-worker-base:local-hartsyinference ../SwarmUI-Worker-Base
docker build --build-arg BASE=swarmui-worker-base:local-hartsyinference -t swarmui-worker-vast:local .
bash tests/smoke/smoke.sh swarmui-worker-vast:local
```

`locks/vast.txt` lists every Python package in the worker's venv at an exact version: the base image's and the Vast SDK's. CI fails when the built image differs from it, and uploads what it found as the `locks-<backend>` artifact: replace `locks/vast.txt` with that artifact's `locks-out/worker.txt`.

What an image was built from, down to every Python package and the bake list, is in the image:

```bash
docker run --rm --entrypoint cat kalebbroo/swarmui-worker-vast:1.0.0-hartsyinference /opt/worker/build-manifest.json
```

### Which base image CI builds on

- **By default** CI builds the base image from source, from the branch in the `BASE_REF` repo variable (`main`).
- **To build on one exact base image**, set the repo variables `BASE_IMAGE_COMFYUI` and `BASE_IMAGE_HARTSYINFERENCE` to that image by digest, for example `kalebbroo/swarmui-worker-base@sha256:...`. Each variable must be the matching backend's image, by digest (`name@sha256:...`), and both must come from the same base commit. Use this to test against a base pull request's image, and for release candidates, which are built on a base release or release candidate.

## Releasing

A release is a tested image given its release tags. Nothing is built for it.

1. Set `BASE_IMAGE_COMFYUI` and `BASE_IMAGE_HARTSYINFERENCE` to the base release (or release candidate) to build on, by digest. Pushing needs the Docker Hub secrets and the repository variable `PUBLISH_IMAGES` set to `true`; without them CI builds and tests but pushes nothing.
2. From `main`, run the **CI** workflow by hand with the release version, three numbers such as `1.0.0`. It will not replace a candidate it already pushed for the same commit, baked image included; a rebuild from a newer commit does. It builds, tests and pushes `rc-1.0.0-<backend>`, then bakes Krea 2 Turbo onto the hartsyinference candidate it just pushed and pushes `rc-1.0.0-hartsyinference-krea2-turbo`.
3. Test those images on real GPUs.
4. Tag the commit they were built from `v1.0.0` and push the tag. The **Release** workflow copies each candidate, by digest, to `1.0.0-<name>` and `1.0-<name>`.

The tag must be `v` and three numbers. The Release workflow first runs a **check** job for the `comfyui`, `hartsyinference` and `hartsyinference-krea2-turbo` images and copies nothing until all pass. It stops if there is no candidate, if the registry cannot be read, if a candidate was built from a different commit than the tag, if its version label is not the tag's version, or if the release tag already points at a different image. A release tag that already points at this candidate is fine, so **Re-run failed jobs** finishes a promotion that failed halfway. The series tag (`1.0-<name>`) only moves forward. There is no `latest` tag. The CI workflow cannot publish a release tag at all.

If the Krea 2 bake fails after the candidates were pushed, use **Re-run failed jobs** on that run. **Re-run all jobs** is refused, because it would replace the candidates already pushed; the bake workflow cannot push `rc-` tags either.

## License

MIT, see [LICENSE](LICENSE).
