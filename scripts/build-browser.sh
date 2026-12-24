#!/usr/bin/env bash
set -euo pipefail

ORIG_PWD="$PWD"
BROWSER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_BIN="${ZENITH_BROWSER_OUT:-${BROWSER_DIR}/bin/zenith-browser}"

export PATH="/usr/local/bin:/root/.cargo/bin:${PATH}"

MODE="release"
TEST_FILTER=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dev)
      MODE="dev"
      shift
      ;;
    --release)
      MODE="release"
      shift
      ;;
    --test)
      MODE="test"
      if [[ $# -gt 1 && "$2" != --* ]]; then
        TEST_FILTER="$2"
        shift
      fi
      shift
      ;;
    -o|--output)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "usage: $0 [--dev|--release|--test [filter]] [-o <output_bin>]" >&2
        exit 2
      fi
      OUT_BIN="$2"
      shift 2
      ;;
    *)
      echo "usage: $0 [--dev|--release|--test [filter]] [-o <output_bin>]" >&2
      exit 2
      ;;
  esac
done

case "$OUT_BIN" in
  /*) ;;
  *) OUT_BIN="${ORIG_PWD}/${OUT_BIN}" ;;
esac

for tool in zig cargo make; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "missing required toolchain: $tool" >&2
    exit 1
  fi
done

cd "$BROWSER_DIR"

# Download prebuilt V8 (.a and on x86_64 linux also .so for -Ddev_fast).
make download-v8

case "$MODE" in
  dev)
    zig build
    mkdir -p "$(dirname "$OUT_BIN")"
    cp -f "${BROWSER_DIR}/zig-out/bin/lightpanda" "$OUT_BIN"
    chmod 0755 "$OUT_BIN"
    echo "[build-browser] dev binary ready: $OUT_BIN"
    ;;
  release)
    OPT="${ZENITH_BROWSER_OPTIMIZE:-ReleaseSmall}"
    if [[ -n "${ZENITH_BROWSER_CPU:-}" ]]; then
      CPU="$ZENITH_BROWSER_CPU"
    else
      case "$(uname -m)" in
        x86_64|amd64) CPU="x86_64_v2" ;;
        *) CPU="baseline" ;;
      esac
    fi
    zig build -Doptimize="$OPT" -Dcpu="$CPU" snapshot_creator -- src/snapshot.bin
    zig build -Doptimize="$OPT" -Dcpu="$CPU" -Dsnapshot_path=../../snapshot.bin
    mkdir -p "$(dirname "$OUT_BIN")"
    cp -f "${BROWSER_DIR}/zig-out/bin/lightpanda" "$OUT_BIN"
    chmod 0755 "$OUT_BIN"
    echo "[build-browser] release (${OPT}, cpu=${CPU}) binary ready: $OUT_BIN"
    ;;
  test)
    if [[ -n "$TEST_FILTER" ]]; then
      make test F="$TEST_FILTER"
    else
      make test
    fi
    ;;
esac
