#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
UNINSTALL=false

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Install pyxec and pyxec-django to ~/bin.
Dependencies are managed inline by uv (no separate install step needed).

Prerequisites:
  - uv installed (https://docs.astral.sh/uv/getting-started/installation/)
  - ipykernel in your project environments (uv add --dev ipykernel)

Options:
  -u, --uninstall    Remove symlinks instead of creating them
  -h, --help         Show this help

EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -u|--uninstall)
      UNINSTALL=true
      shift
      ;;
    -h|--help)
      usage; exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

link_bin() {
  local src="$1" dst="$2"
  if [[ "$UNINSTALL" == true ]]; then
    if [[ -L "$dst" && "$(readlink "$dst")" == "$src" ]]; then
      rm "$dst"
      echo "removed   $dst"
    elif [[ -e "$dst" ]]; then
      echo "skipped   $dst  (exists but is not a symlink to this repo)"
    else
      echo "skipped   $dst  (not found)"
    fi
  else
    if [[ -L "$dst" && "$(readlink "$dst")" == "$src" ]]; then
      echo "exists    $dst"
    elif [[ -e "$dst" ]]; then
      echo "conflict  $dst  (exists but points elsewhere — skipping)"
    else
      ln -s "$src" "$dst"
      echo "linked    $dst -> $src"
    fi
  fi
}

mkdir -p "$HOME/bin"
chmod +x "$REPO_DIR/bin/pyxec" "$REPO_DIR/bin/pyxec-django"

link_bin "$REPO_DIR/bin/pyxec"        "$HOME/bin/pyxec"
link_bin "$REPO_DIR/bin/pyxec-django" "$HOME/bin/pyxec-django"

if [[ "$UNINSTALL" == false ]]; then
  echo ""
  echo "Done. Verify with: pyxec --help"
fi
