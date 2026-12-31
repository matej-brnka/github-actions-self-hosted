# GitHub Actions Local Runner

Run GitHub Actions on your own Mac when the free monthly minutes run out, and
switch back with one command. GitHub keeps doing everything else: triggers,
secrets, variables, environments, logs, artifacts and history.

```console
$ ci-runner local          # new jobs run on this Mac
$ ci-runner cloud          # new jobs run on GitHub again
```

It uses the official GitHub Actions Runner in isolated Ubuntu 24.04 machines on
[OrbStack](https://orbstack.dev). There is no server, public IP address, tunnel or
extra CI system.

> [!WARNING]
> Use it for **private repositories whose contributors you trust**. A workflow is
> code that runs on your Mac. It is well separated from your files, but not a
> sandbox for hostile code. Read the [security model](docs/SECURITY-MODEL.md).

## Requirements

- macOS on Apple Silicon or Intel, with about 10 GB of free disk space
- [OrbStack](https://orbstack.dev) (check its license terms for commercial use)
- [GitHub CLI](https://cli.github.com), signed in: `gh auth login`
- `jq`, which is part of recent macOS versions
- Admin access to the repositories

```sh
brew install orbstack gh jq
```

## Install

```sh
git clone https://github.com/matej-brnka/github-actions-self-hosted.git ~/.ci-runner
~/.ci-runner/install.sh
```

This links `ci-runner` into `~/.local/bin` and prepares a Linux machine, which takes
a few minutes. Running it again is safe. Options such as `--cpus 6 --memory 8G --disk 60G`
limit each machine; they apply to machines created afterwards.

No second Docker is installed. Jobs use OrbStack's Docker engine through a small
gateway that hides your development containers and volumes from them.

## Use

**1. Add a repository.** This registers a runner. Nothing changes for your workflows yet.

```sh
ci-runner add my-name/my-repo
```

**2. Let its workflows choose the runner.** Do this once, in every job:

```yaml
jobs:
  test:
    runs-on: ${{ vars.CI_RUNNER || 'ubuntu-latest' }}
```

**3. Switch whenever you like.** No more code changes are needed.

```sh
ci-runner local my-name/my-repo    # or --all
ci-runner cloud my-name/my-repo    # or --all
```

`cloud` changes the setting first, then waits for jobs already given to the local
runner and stops it. GitHub cannot move an existing job to another runner: to do
that, cancel the run and start it again after switching.

Inside a managed repository, or when there is only one, you can leave out its name.

## Commands

| Command | What it does |
|---|---|
| `ci-runner install` | Install, or repair an installation |
| `ci-runner add TARGET` | Register a runner for `owner/repo` or `org:name` |
| `ci-runner remove TARGET` | Unregister it and delete its Linux machine |
| `ci-runner list` | List managed repositories |
| `ci-runner local [TARGET\|--all]` | Switch to the local runner |
| `ci-runner cloud [TARGET\|--all]` | Switch to GitHub-hosted runners |
| `ci-runner status` | Show machines, runners, modes, jobs, disk space and usage |
| `ci-runner start` / `stop` | Start or stop runners without switching |
| `ci-runner logs [TARGET] [-f]` | Show runner logs; `--gateway` for the Docker gateway |
| `ci-runner clean [TARGET] [--caches]` | Remove job leftovers, optionally caches too |
| `ci-runner update` | Update ci-runner and packages in the machines |
| `ci-runner doctor` | Find configuration problems |
| `ci-runner uninstall` | Remove everything it created |

`ci-runner --help` lists all options.

## Good to know

- **Your Mac must be awake.** While it sleeps, jobs wait. GitHub fails a job that has
  been queued for 24 hours. Use `ci-runner cloud` before you leave.
- **One job at a time per repository.** Other jobs, including a matrix, wait their turn.
- **Apple Silicon runs jobs on ARM64**, while `ubuntu-latest` is AMD64. Most tools
  support both. See [compatibility](docs/COMPATIBILITY.md) for the exceptions.
- **Not everything on GitHub-hosted runners is preinstalled.** Use `setup-*` actions
  to install the versions you need.
- **Remaining minutes** need one more permission to show in `status`:
  `gh auth refresh -h github.com -s user`
- **Public repositories** are refused, because anyone can open a pull request. They have
  free GitHub-hosted runners anyway.
- **Organizations**: `ci-runner add org:name` needs a paid plan and
  `gh auth refresh -h github.com -s admin:org`. On GitHub Free, add the repositories one by one.

## Example workflows

| Workflow | Shows |
|---|---|
| [`playwright.yml`](examples/workflows/playwright.yml) | E2E tests with a database, three browsers, reports; uses the [example app](examples/playwright-app) |
| [`test.yml`](examples/workflows/test.yml) | Django and React: lint, tests, build |
| [`docker-deploy.yml`](examples/workflows/docker-deploy.yml) | AMD64 and ARM64 image, GHCR, deployment over SSH |
| [`release-please.yml`](examples/workflows/release-please.yml) | Automated releases |

## When something is wrong

Start with `ci-runner doctor`.

| Problem | Solution |
|---|---|
| Job stays "Queued" | `ci-runner start`, or `ci-runner cloud` and re-run the job |
| Switching failed for some repositories | The output says which. Fix the cause and repeat the command |
| "events from forks" error | Intended: such jobs run only on GitHub-hosted runners |
| "is not allowed on the local runner" from Docker | See [Docker limits](docs/COMPATIBILITY.md#docker) |
| `remove` fails because the repository is gone | `ci-runner remove TARGET --force` |

## Uninstall

```sh
ci-runner uninstall
rm -rf ~/.ci-runner
```

Repositories are switched to GitHub-hosted runners first. OrbStack, your containers
and downloaded Docker images stay.

## More

[Design](docs/DESIGN.md) · [Security model](docs/SECURITY-MODEL.md) ·
[Compatibility](docs/COMPATIBILITY.md) · [What was tested](docs/VERIFICATION.md) ·
[Contributing](CONTRIBUTING.md) · [MIT License](LICENSE)
