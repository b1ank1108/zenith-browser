#!/usr/bin/env bash
# Merge upstream Lightpanda browser changes into this repository.
# Exit codes: 0 clean (or --dry-run), 1 conflicts written (--apply), >=2 error.
set -euo pipefail

BROWSER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UPSTREAM="https://github.com/lightpanda-io/browser.git"
CACHE="$HOME/.cache/zenith-browser-upstream/lightpanda.git"
UPSTREAM_DOC="$BROWSER_DIR/UPSTREAM.md"
BUILD_CACHES=(.lp-cache .zig-cache zig-out zig-pkg src/rust/target src/snapshot.bin bin)

scratch=""
cleanup() {
  if [[ -n $scratch ]]; then
    rm -rf -- "$scratch"
  fi
}
on_err() {
  local rc=$?
  if (( rc == 1 )); then
    exit 2
  fi
  exit "$rc"
}
trap cleanup EXIT
trap on_err ERR

die() {
  printf 'error: %s\n' "$*" >&2
  exit 2
}

usage() {
  cat >&2 <<EOF
usage: $0 (--dry-run | --apply) <upstream-ref>
exit codes: 0 clean (or --dry-run), 1 conflicts written (--apply), >=2 error
EOF
  exit 2
}

if [[ $# -ne 2 || ( $1 != --dry-run && $1 != --apply ) || $2 == -* ]]; then
  usage
fi
mode=$1
upstream_ref=$2

# A caller inside a Git hook can export its own index and object paths.
mapfile -t git_vars < <(git rev-parse --local-env-vars)
unset "${git_vars[@]}"

if ! git check-ref-format "refs/zenith/$upstream_ref"; then
  usage
fi

read_base_sha() {
  [[ -f "$UPSTREAM_DOC" ]] || die "missing $UPSTREAM_DOC"
  local line
  local prefix='迁入基线[[:space:]]*Commit(：|:)[[:space:]]*'
  local re_quoted="${prefix}\`([0-9a-fA-F]{40})\`"
  local re_bare="${prefix}([0-9a-fA-F]{40})([^0-9a-fA-F]|$)"
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ $line =~ $re_quoted || $line =~ $re_bare ]]; then
      printf '%s\n' "${BASH_REMATCH[2],,}"
      return 0
    fi
  done < "$UPSTREAM_DOC"
  die "missing or invalid base commit SHA in $UPSTREAM_DOC"
}

check_clean_browser_tree() {
  local status_file="$scratch/browser-status"
  local excludes=()
  local p
  for p in "${BUILD_CACHES[@]}"; do
    excludes+=(":(top,exclude)$p")
  done
  if ! git -C "$BROWSER_DIR" status --porcelain=v1 -uall -z -- . "${excludes[@]}" > "$status_file"; then
    die "failed to inspect git status in $BROWSER_DIR"
  fi
  if [[ -s "$status_file" ]]; then
    echo "error: refusing --apply with uncommitted changes in $BROWSER_DIR:" >&2
    tr '\0' '\n' < "$status_file" >&2
    exit 2
  fi
}

resolve_upstream() {
  local ref=$1
  if [[ $ref =~ ^[0-9a-fA-F]{40}$ ]] && git --git-dir="$CACHE" rev-parse --verify -q "$ref^{commit}"; then
    return 0
  fi
  git --git-dir="$CACHE" fetch --quiet --no-tags --no-write-fetch-head --depth=1 \
    "$UPSTREAM" "+$ref:refs/zenith/$ref" || die "failed to fetch upstream ref: $ref"
  git --git-dir="$CACHE" rev-parse --verify "refs/zenith/$ref^{commit}" || die "invalid upstream commit: $ref"
}

is_build_cache_path() {
  local p
  for p in "${BUILD_CACHES[@]}"; do
    if [[ $1 == "$p" || $1 == "$p/"* ]]; then
      return 0
    fi
  done
  return 1
}

apply_merged_tree() {
  local ours_tree=$1
  local merged_tree=$2
  local diff_file=".git/apply-diff"
  local meta rel_path dst_mode src_oid dst_oid status target dir link_target

  git diff-tree -r --raw -z --no-renames "$ours_tree" "$merged_tree" > "$diff_file"

  while IFS= read -r -d '' meta && IFS= read -r -d '' rel_path; do
    IFS=' ' read -r _ _ _ _ status <<< "$meta"
    [[ $status == D ]] || continue
    if is_build_cache_path "$rel_path"; then
      continue
    fi
    target="$BROWSER_DIR/$rel_path"
    rm -f -- "$target"
    dir="$(dirname -- "$target")"
    while [[ $dir != "$BROWSER_DIR" && $dir == "$BROWSER_DIR/"* ]]; do
      rmdir -- "$dir" 2>/dev/null || break
      dir="$(dirname -- "$dir")"
    done
  done < "$diff_file"

  while IFS= read -r -d '' meta && IFS= read -r -d '' rel_path; do
    IFS=' ' read -r _ dst_mode src_oid dst_oid status <<< "$meta"
    [[ $status != D ]] || continue
    if is_build_cache_path "$rel_path"; then
      continue
    fi
    target="$BROWSER_DIR/$rel_path"
    mkdir -p -- "$(dirname -- "$target")"
    case "$dst_mode" in
      100644|100755)
        if [[ $status == A || $status == T || $src_oid != "$dst_oid" ]]; then
          rm -f -- "$target"
          git cat-file blob "$dst_oid" > "$target"
        fi
        if [[ $dst_mode == 100755 ]]; then
          chmod +x -- "$target"
        else
          chmod -x -- "$target"
        fi
        ;;
      120000)
        rm -f -- "$target"
        link_target="$(git cat-file blob "$dst_oid")"
        ln -s -- "$link_target" "$target"
        ;;
      *)
        die "unsupported git mode $dst_mode for $rel_path"
        ;;
    esac
  done < "$diff_file"
}

read_v8_pin() {
  local commit=$1
  local action
  action="$(git --git-dir="$CACHE" show "$commit:.github/actions/install/action.yml" 2>/dev/null)" || return 0
  printf '%s\n' "$action" | awk '
    /^  zig-v8:[[:space:]]*$/ { key = "tag"; next }
    /^  v8:[[:space:]]*$/     { key = "ver"; next }
    /^  [^ ]/                 { key = "" }
    key != "" && /^[[:space:]]*default:[[:space:]]*/ {
      val = $0
      sub(/^[[:space:]]*default:[[:space:]]*/, "", val)
      sub(/[[:space:]]*(#.*)?$/, "", val)
      gsub(/^[\047"]|[\047"]$/, "", val)
      vals[key] = val
      key = ""
    }
    END {
      if (vals["tag"] != "" && vals["ver"] != "") print vals["tag"] " / " vals["ver"]
      else if (vals["tag"] != "") print vals["tag"]
      else if (vals["ver"] != "") print vals["ver"]
    }
  '
}

print_prebuilt_v8() {
  local base_v8 theirs_v8
  base_v8="$(read_v8_pin "$1")"
  theirs_v8="$(read_v8_pin "$2")"
  if [[ -z $base_v8 && -z $theirs_v8 ]]; then
    printf 'Prebuilt V8: unknown\n'
  elif [[ $base_v8 == "$theirs_v8" ]]; then
    printf 'Prebuilt V8: %s (unchanged)\n' "$theirs_v8"
  else
    printf 'Prebuilt V8: %s -> %s (download required)\n' "${base_v8:-unknown}" "${theirs_v8:-unknown}"
  fi
}

BASE="$(read_base_sha)"

start=$EPOCHREALTIME
scratch="$(mktemp -d /tmp/zenith-browser-sync.XXXXXXXX)"

if [[ $mode == --apply ]]; then
  check_clean_browser_tree
fi

if [[ ! -f "$CACHE/HEAD" ]]; then
  git init --quiet --bare "$CACHE"
fi
base="$(resolve_upstream "$BASE")"
theirs="$(resolve_upstream "$upstream_ref")"

# Keep the index, local snapshot and merge result in the disposable repository.
cd "$scratch"
git init --quiet
export GIT_ALTERNATE_OBJECT_DIRECTORIES="$CACHE/objects"
tar_excludes=(--exclude=.git --exclude=__pycache__)
for p in "${BUILD_CACHES[@]}"; do
  tar_excludes+=("--exclude=./$p")
done
tar -C "$BROWSER_DIR" "${tar_excludes[@]}" -cf - . | tar -xf -
git ls-files --others -z | git update-index --add -z --stdin
ours="$(git write-tree)"
git update-ref refs/tags/ours "$ours"
git update-ref refs/tags/theirs "$theirs"

result=0
git merge-tree --write-tree --merge-base="$base" --name-only --no-messages -z \
  ours theirs > .git/merge-result || result=$?
if (( result > 1 )); then
  exit "$result"
fi

IFS= read -r -d '' merged < .git/merge-result
if [[ $mode == --apply ]]; then
  apply_merged_tree "$ours" "$merged"
fi

printf 'Base: %s\nUpstream: %s\n' "$base" "$theirs"
files=0
total=0
{
  IFS= read -r -d '' _
  while IFS= read -r -d '' file; do
    hunks=0
    if [[ $(git cat-file -t "$merged:$file" 2>/dev/null || true) == blob ]]; then
      hunks="$(git cat-file blob "$merged:$file" | LC_ALL=C awk -v marker="<<<<<<< ours" \
        'index($0, marker) == 1 { n++ } END { print n+0 }')"
    fi
    printf '%s\tconflict hunks: %d\n' "$file" "$hunks"
    files=$((files + 1))
    total=$((total + hunks))
  done
} < .git/merge-result
printf 'Conflicted files: %d\nConflict hunks: %d\n' "$files" "$total"
if [[ $mode == --apply ]]; then
  print_prebuilt_v8 "$base" "$theirs"
fi
awk -v start="$start" -v end="$EPOCHREALTIME" 'BEGIN { printf "Elapsed seconds: %.3f\n", end-start }'

if [[ $mode == --apply ]] && (( result == 1 )); then
  exit 1
fi
