#!/usr/bin/env bash
umask 0022
set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

printf '== Shell syntax checks ==\n'
mapfile -d '' -t shell_files < <(
  find "$ROOT/scripts" "$ROOT/tests" -type f -name '*.sh' -print0 | sort -z
)
if ((${#shell_files[@]} == 0)); then
  echo 'ERROR: no shell scripts found under scripts/ or tests/' >&2
  exit 1
fi
failures=0
syntax_passes=0
test_passes=0
for script in "${shell_files[@]}"; do
  printf 'bash -n %s\n' "${script#"$ROOT"/}"
  if bash -n "$script"; then
    syntax_passes=$((syntax_passes + 1))
  else
    printf 'FAIL: syntax check: %s\n' "${script#"$ROOT"/}" >&2
    failures=$((failures + 1))
  fi
done

printf '\n== Shell regression tests ==\n'
mapfile -d '' -t test_files < <(
  find "$ROOT/tests" -type f -name 'test-*.sh' -print0 | sort -z
)
if ((${#test_files[@]} == 0)); then
  echo 'ERROR: no tests/test-*.sh regression tests found' >&2
  exit 1
fi
for test_script in "${test_files[@]}"; do
  printf '\n-- %s --\n' "${test_script#"$ROOT"/}"
  if bash "$test_script"; then
    test_passes=$((test_passes + 1))
  else
    status=$?
    printf 'FAIL: %s (exit %d)\n' "${test_script#"$ROOT"/}" "$status" >&2
    failures=$((failures + 1))
  fi
done

printf '\n== Test summary ==\n'
printf 'Syntax: %d/%d passed; regression tests: %d/%d passed; failures: %d.\n' \
  "$syntax_passes" "${#shell_files[@]}" "$test_passes" "${#test_files[@]}" "$failures"
((failures == 0)) || exit 1
printf 'PASS: all shell syntax checks and regression tests passed.\n'
