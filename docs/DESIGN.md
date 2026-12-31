# Technical design

## Goal

GitHub keeps orchestrating CI/CD. This project only decides *where* jobs run: on
GitHub-hosted runners, or on the official self-hosted runner in a Linux machine
on your Mac. The choice is one repository variable, `CI_RUNNER`.

## Overview

```
GitHub ── vars.CI_RUNNER ──► ubuntu-latest   GitHub-hosted
                        └──► local-ci        this project (outbound HTTPS only)

macOS    ci-runner CLI ── gh ──► GitHub API
  └─ OrbStack
       ├─ ci-runner-base         machine, provisioned once, normally stopped
       ├─ ci-runner-<repo A>     clone: runner service, port forwarder ─┐ unix
       ├─ ci-runner-<repo B>     clone: runner service, port forwarder ─┤ sockets
       └─ Docker engine                                                 │
            ├─ ci-runner-gateway ◄──────────────────────────────────────┘
            ├─ containers created by jobs
            └─ your development containers (invisible to jobs)
```

## Decisions

| Decision | Why |
|---|---|
| **One Linux machine per registration**, cloned from a base machine | Jobs of different repositories cannot collide on files or ports. Clones are copy-on-write, so they are quick and small |
| **Isolated machines** (`--isolated --isolate-network`) | No macOS files, `mac` command or SSH agent, and no access to other machines or the host |
| **OrbStack's Docker engine, no second one** | Less to install and run. Machines contain only the Docker client |
| **A gateway in front of the engine** | See below |
| **Persistent runner with cleanup hooks** | Keeps caches and needs no long-lived GitHub credential in the machine. Ephemeral runners need a new token for every job |
| **Bash 3.2, `gh`, `jq`** | Nothing else is needed on the Mac. The gateway and forwarder use only Python's standard library, inside Linux |
| **State in one JSON file without secrets** | `~/.config/ci-runner/config.json`. The GitHub login stays in the macOS Keychain |
| **GitHub is the source of truth** | `status` reads the variable and runners from GitHub and compares them with the stored mode |

## Docker gateway

An isolated machine cannot reach OrbStack's engine, and a machine that is not isolated
could run any command on the Mac. Sharing the engine directly would also be dangerous:
`docker compose down -v` in a CI checkout named like a local project would delete that
project's database.

All OrbStack machines and the engine share one kernel, and the engine can mount a
machine's file system at `/mnt/machines/<name>`. The gateway container therefore creates
unix sockets directly inside each machine, without any network connection:

- **`docker.sock`** passes on the Docker API. It labels everything a machine creates,
  hides everything else, and translates bind mounts to the machine's file system.
- **`ports.sock`** makes published ports available on the machine's `localhost`, where
  workflows expect them. On the engine they get a free port, so `5432:5432` works even if
  your development database uses 5432. A container's start is confirmed only once
  its ports are reachable.

## Switching

`local`: check visibility → start the machine → register again if GitHub removed the
runner → wait until GitHub reports it online → set the variable → read it back. If
anything fails before the variable is set, it is not touched.

`cloud`: set the variable → read it back → wait for runs that already have jobs on
the local label → stop the machine. If the wait times out, the machine keeps running
and the command says so.

With `--all`, each repository is switched independently. Each result is printed, and
the exit code is non-zero if any failed. Repeating the command is safe.

## Job lifecycle

- **Job started hook**: rejects events from forks, then cleans up. It runs before service
  containers are created. A failure fails the job.
- **Job completed hook**: removes containers, networks, volumes and home directory
  leftovers. The runner calls it for failed and cancelled jobs too.

## Organizations

An organization registration uses one shared runner and an organization variable. On
GitHub Free, organization variables do not reach private repositories, so the CLI
asks you to add the repositories individually.

## Repository layout

| Path | Content |
|---|---|
| `install.sh`, `bin/ci-runner` | Installation and CLI entry point |
| `lib/` | CLI parts: `common`, `config` (state), `github` (API), `machine` (OrbStack), `commands` |
| `guest/` | Scripts that run inside the Linux machines |
| `gateway/` | Docker gateway |
| `config/` | Example configuration |
| `examples/` | Reference workflows and an E2E example app |
| `tests/` | Unit, CLI and integration tests |

## Possible extensions

Automatic switching by remaining minutes, several parallel runners per repository,
and a fresh machine for every job.
