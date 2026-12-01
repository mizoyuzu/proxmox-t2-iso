#!/usr/bin/env bash
# Pack a cpio newc archive with normalized ordering, ownership, inode metadata,
# and timestamps. With no member arguments, archive the complete source tree.
set -euo pipefail

if (( $# < 1 )); then
  printf 'usage: %s SOURCE_DIR [MEMBER ...]\n' "$0" >&2
  exit 2
fi

source_dir=$(cd -- "$1" && pwd -P) || {
  printf 'ERROR: cpio source directory does not exist: %s\n' "$1" >&2
  exit 1
}
shift
source_date_epoch=${SOURCE_DATE_EPOCH:-946684800}
if [[ ! $source_date_epoch =~ ^[0-9]+$ ]]; then
  printf 'ERROR: SOURCE_DATE_EPOCH must be a non-negative integer: %s\n' "$source_date_epoch" >&2
  exit 1
fi

list_file=$(mktemp)
trap 'rm -f -- "$list_file"' EXIT

(
  cd -- "$source_dir"
  if (( $# == 0 )); then
    find . -print0 | LC_ALL=C sort -z > "$list_file"
  else
    for member in "$@"; do
      case "$member" in
        /*|..|../*|*/../*|*/..)
          printf 'ERROR: archive members must stay within SOURCE_DIR: %s\n' "$member" >&2
          exit 2
          ;;
      esac
      if [[ ! -e $member && ! -L $member ]]; then
        printf 'ERROR: cpio member does not exist: %s\n' "$member" >&2
        exit 1
      fi
    done
    printf '%s\0' "$@" | LC_ALL=C sort -z > "$list_file"
  fi

  # Normalize metadata in place without changing file modes, symlink targets,
  # or special-file types. touch -h updates symlink timestamps, not targets.
  xargs -0 -r touch -h -d "@$source_date_epoch" -- < "$list_file"
  cpio --null -o -H newc --owner=0:0 --reproducible --quiet < "$list_file"
)
