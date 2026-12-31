#!/usr/bin/env bash
# Link the ci-runner command and set up the Linux machine. Safe to run again.
# Options are passed to `ci-runner install`; BIN_DIR changes where the link goes.
set -euo pipefail
root=$(cd "$(dirname "$0")" && pwd)
bin_dir=${BIN_DIR:-$HOME/.local/bin}
link=$bin_dir/ci-runner

if [ -e "$link" ] && [ ! -L "$link" ]; then
  echo "$link exists and is not a link; not overwriting it." >&2
  exit 1
fi
mkdir -p "$bin_dir"
ln -sfn "$root/bin/ci-runner" "$link"
case ":$PATH:" in
  *":$bin_dir:"*) ;;
  *) echo "Add $bin_dir to your PATH, for example in ~/.zshrc:  export PATH=\"$bin_dir:\$PATH\"" ;;
esac
exec "$root/bin/ci-runner" install "$@"
