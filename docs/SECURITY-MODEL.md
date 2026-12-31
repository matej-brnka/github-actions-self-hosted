# Security model

A self-hosted runner executes whatever the workflows contain. The aim here is that
trusted CI code cannot damage your Mac or development environment **by accident**, and
that untrusted code does not get to run. It is not designed to contain an attacker who
can already run code in a job.

## What protects you

| Risk | Protection |
|---|---|
| Jobs read or change files on the Mac | Each runner is in an isolated OrbStack machine: no shared folders, no `mac` command, no SSH agent |
| Jobs reach services on the Mac or in other machines | The machines' network isolation blocks host and machine addresses. The internet stays reachable |
| Jobs of one repository affect another | One machine per registration |
| Jobs delete development containers or databases | The Docker gateway shows a machine only what it created itself |
| Code from forks | Public repositories are refused by default. A hook also fails every job started from a fork |
| Leftovers between jobs | Containers, networks, volumes, checkouts and the home directory (SSH keys, registry logins) are removed |
| Leaked GitHub credentials | Your GitHub login stays in the macOS Keychain. Machines receive only a short-lived registration token, on standard input |

## What remains

**The runner is persistent.** A job has `sudo` in its machine, as on GitHub-hosted
runners, so malicious code could change the machine and wait for the secrets of later
jobs. Anyone who can push a branch can run a job. If in doubt, run
`ci-runner remove` and `ci-runner add`, which creates a new machine.

**Caches are kept** between jobs of the same registration: `~/.cache`, `~/.npm`,
downloaded tools and actions. `ci-runner clean --caches` removes them.

**The Docker engine is shared with your development.** Access to a Docker socket normally
means full control of the engine and, with OrbStack, of the Mac files it can mount.
The gateway therefore

- limits containers, networks and volumes to those created by the same machine;
- keeps bind mounts inside the machine's own file system;
- refuses privileged containers, host namespaces, devices and dangerous capabilities;
- never deletes images or build cache.

Known gaps, all of which need deliberate misuse:

- BuildKit containers may be privileged, because `docker/setup-buildx-action` needs it.
  An image can be tagged to look like BuildKit, which leads to full control of the engine.
- A symbolic link swapped at the right moment could redirect a bind mount.
- Images and build cache are common. A job can read local images and overwrite a tag such
  as `myapp:latest`. Do not keep secrets in images.
- Containers of jobs run outside the machine: its network isolation, CPU and memory
  limits do not apply to them. They can reach services on the Mac.

**OrbStack machines share one kernel.** OrbStack itself says that isolated machines are
[not a full security boundary](https://docs.orbstack.dev/machines/isolated).

**`--allow-public`** leaves only the fork check between strangers and your Mac. Also
require approval for all outside contributors in the repository settings.

## Recommendations

- Keep "Run workflows from fork pull requests" off. `ci-runner doctor` checks it.
- Give `permissions:` explicitly in workflows, and protect deployment environments.
- Switch back to `cloud` when you do not need the local runner.
