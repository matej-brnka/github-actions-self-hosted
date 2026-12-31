# Contributing

Issues and pull requests are welcome. For larger changes, open an issue first.

## Tests

```sh
shellcheck bin/ci-runner install.sh lib/*.sh guest/*.sh tests/integration.sh tests/stubs/*
python3 -m unittest discover tests     # Docker gateway
npx bats@1.13.0 tests                  # CLI and job hooks, with fake gh, orb and docker
tests/integration.sh                   # real OrbStack; needs `ci-runner install` first
```

The first three also run in CI. Run the integration test yourself when you change
`gateway/`, `guest/` or `lib/machine.sh`. It works on your real Docker engine, so it
must never prune, and may only delete objects it created itself.

## Rules

- Scripts in `bin/` and `lib/` must work with Bash 3.2, which macOS ships.
- No new dependencies on the Mac without a good reason.
- Never print or store tokens. Pass them on standard input.
- Commit messages follow [Conventional Commits](https://www.conventionalcommits.org).
  Release Please uses them for the version number and changelog.
