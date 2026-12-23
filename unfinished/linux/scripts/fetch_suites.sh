#!/usr/bin/env bash
# Fetch the external compliance suites at pinned, known-good revisions.
#
#   riscv-tests      : self-checking per-instruction tests (rv64ui ...)
#   riscv-arch-test  : RISC-V International architectural tests, tag 2.7.4.
#                      2.7.x is the last release that ships pre-generated
#                      reference signatures (later releases need the Sail
#                      model + RISCOF to generate them).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TP="$ROOT/third_party"
mkdir -p "$TP"

RISCV_TESTS_REV=d11abcf43810c3f3abcb3e033d4b7de165cd07e7
ARCH_TEST_TAG=2.7.4

if [ ! -d "$TP/riscv-tests/.git" ]; then
  git clone https://github.com/riscv-software-src/riscv-tests.git "$TP/riscv-tests"
fi
git -C "$TP/riscv-tests" fetch -q origin
git -C "$TP/riscv-tests" checkout -q "$RISCV_TESTS_REV"
git -C "$TP/riscv-tests" submodule update --init --depth 1 env

if [ ! -d "$TP/riscv-arch-test/.git" ]; then
  git clone --depth 1 --branch "$ARCH_TEST_TAG" \
    https://github.com/riscv-non-isa/riscv-arch-test.git "$TP/riscv-arch-test"
fi

echo "Suites ready in $TP"
