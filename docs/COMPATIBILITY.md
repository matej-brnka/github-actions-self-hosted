# Compatibility

The local runner is Ubuntu 24.04, like `ubuntu-latest`, but it is not a copy of GitHub's
image. For reproducible results, install exact tool versions in the workflow.

## Differences from GitHub-hosted runners

| | GitHub-hosted | Local |
|---|---|---|
| Architecture | AMD64 | ARM64 on Apple Silicon, AMD64 on Intel Macs |
| Preinstalled | Hundreds of tools | Git, Git LFS, `gh`, Python 3.12, build tools, `jq`, Docker client with Buildx and Compose |
| Lifetime | New machine for each job | Same machine, cleaned between jobs; caches stay |
| Parallel jobs | Many | One per registration |
| Docker engine | In the same machine | OrbStack's, through the gateway |

Not preinstalled, for example: Node.js, browsers, database clients, cloud CLIs, Java,
.NET, Go. Use `actions/setup-node`, `actions/setup-python` and similar, or
`sudo apt-get install`.

## Architecture

- Do not hard-code `x64` or `amd64` in download addresses. Use `runner.arch`
  (`X64` or `ARM64`) and put it into cache keys.
- AMD64 *containers* run on Apple Silicon through emulation, more slowly:
  `docker run --platform linux/amd64 …`. Plain AMD64 programs outside containers do not
  run without extra libraries.
- An image built without `platforms:` gets the architecture of the runner. Always set
  `platforms: linux/amd64` for images deployed to ordinary servers.

## Docker

Builds, `docker run`, Compose, service containers, container jobs and Buildx work
without changes. These things differ:

| Situation | What happens |
|---|---|
| `ports: ["5432:5432"]` | Reachable at `localhost:5432` in the job as usual. The engine uses another, free port, which `docker port` shows. TCP only |
| Container connects to a process started by a step (`host.docker.internal`) | Does not work: containers run outside the machine. Run both sides in containers, or connect from the job to the container |
| `--network host`, `--privileged`, devices, Docker-in-Docker | Refused |
| Bind mounts of `/proc`, `/sys`, `/dev`, `/run` | Refused, except the Docker socket |
| Fixed `container_name:` | Fails if your development uses the same name on this Mac |
| Compose project name | Set by `COMPOSE_PROJECT_NAME`, which overrides `name:` in the file. Avoid `-p` with a name used in development |
| `docker rmi`, `docker image prune`, `docker builder prune` | Succeed without deleting anything, because images are shared with development |

Images of jobs therefore accumulate. Review them with `docker system df` and remove them
yourself, for example with `docker image prune`.

## End-to-end tests

| Tool | ARM64 Linux | Note |
|---|---|---|
| Playwright | Chromium, Firefox, WebKit | `npx playwright install --with-deps`. Branded Chrome and Edge channels may be missing |
| Cypress | Electron, Firefox | Needs `xvfb` and libraries from `apt-get`; see the [Cypress docs](https://docs.cypress.io/app/get-started/install-cypress). Tested with Electron |
| Selenium | Chromium, Firefox | Use the `selenium/standalone-*` images as a service container. The application must run in a container too, see [Docker](#docker) |

- Install tools and browsers in the workflow, in the version your project uses.
- Browsers in `~/.cache` stay on the local runner. On GitHub-hosted runners use
  `actions/cache`, as the [example](../examples/workflows/playwright.yml) does.
- Start the application in a step and wait for a health check. Databases belong in
  `services:` with `--health-cmd`.
- Upload reports with `if: ${{ !cancelled() }}`, so that they are kept after a failure.
- The number of parallel tests is limited by the machine: see `--cpus` and `--memory`
  of `ci-runner install`.
- Test containers, networks and volumes are removed after every job, including
  failed ones.

## Deployment, caches and artifacts

- SSH works to servers on the internet. Whether servers in your local network are
  reachable depends on OrbStack's network isolation; test it first.
- `actions/cache` and artifacts work, but every transfer goes over your internet
  connection. Locally, the kept `~/.cache` and `~/.npm` are often faster.
- Secrets, variables and environments follow the same rules as on GitHub-hosted runners.
