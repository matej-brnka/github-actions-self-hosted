# What was tested

Version 0.1.0, 31 December 2026: macOS 27.3 on Apple Silicon, OrbStack 2.3.2,
Docker Engine 29.10.2, GitHub Actions Runner 2.339.1.

## Verified on real OrbStack

- Installation, repeated installation, update of the base machine, `status`, `doctor`,
  refusal of a public repository, `install.sh` and uninstallation (with no repository added)
- `tests/integration.sh`:
  - machines cannot reach macOS files, `mac` commands or services on the Mac
  - development containers and volumes are invisible to jobs and survive
  - published ports on `localhost`, also when development uses the same port
  - bind mounts, also from `/tmp`, `docker cp`, standard input, exit codes, the Docker socket in a container
  - Compose with health checks, a service network and volumes
  - AMD64 and ARM64 builds with the default and `docker-container` builders
  - cleanup after an interrupted job; Docker after a machine restart
- The Playwright example on ARM64: application, PostgreSQL in a container at
  `localhost:5432`, tests in Chromium, Firefox and WebKit in parallel
- Cypress 16.7.0 with Electron on ARM64: one trivial test
- Selenium: a session in the ARM64 `selenium/standalone-chromium` container

## Verified with fake services

- All switching, partial failure, repeated registration, removal and uninstall logic,
  against fake `gh` and `orb` commands
- Rejection of fork events and cleanup in the job hooks
- `docker system prune` and other bulk deletion through the gateway, against a fake
  engine, so that no real data was at risk

## Not verified yet

**Nothing below has run against GitHub.** It needs a private test repository:

- registration, the runner showing as online, and a real job with its logs
- the job hooks called by the real runner, including for failed and cancelled jobs
  (checked only in the runner's source code)
- `local` and `cloud` with real runs, and removal from GitHub
- service containers and container jobs started by the runner itself; the same Docker
  features were tested by hand
- artifacts, cache, secrets, environments, GHCR push, Release Please and SSH deployment
- organizations, and reading usage from the billing API (needs the `user` scope)

Also not tested: Intel Macs, and behaviour after OrbStack or the Mac restarts.

## Assumptions

- Organization variables do not reach private repositories on GitHub Free. This is
  long-standing behaviour, but we did not find it in the current documentation.
- Self-hosted runner minutes are free. GitHub announced a fee of 0.002 USD per minute in
  December 2025 and postponed it. Check the
  [current pricing](https://docs.github.com/en/billing/concepts/product-billing/github-actions).
- GitHub removes a runner after
  [14 days offline](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/remove-runners).
  `ci-runner local` registers it again.
- `/mnt/machines` in OrbStack's engine is not documented by OrbStack and could change.
  `tests/integration.sh` would detect that.
