#!/usr/bin/env bash
set -Eeuo pipefail

if (( $# != 3 )); then
  printf 'usage: %s SOURCE_DIR PAYLOAD_FIRMWARE_DIR INITRD_FIRMWARE_DIR\n' "$0" >&2
  exit 2
fi

source_dir=$1
payload_dir=$2
initrd_dir=$3

if [[ ! -d "$source_dir" ]]; then
  printf 'ERROR: firmware source directory does not exist: %s\n' "$source_dir" >&2
  exit 1
fi

mkdir -p -- "$payload_dir" "$initrd_dir"
cp -a -- "$source_dir"/. "$payload_dir"/
cp -a -- "$source_dir"/. "$initrd_dir"/
