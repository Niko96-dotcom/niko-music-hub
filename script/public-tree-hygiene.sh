#!/usr/bin/env bash
# Checks the tracked tree for release-hostile files and credential-shaped content. --include-untracked also
# checks untracked files. --public-release also refuses private planning or agent state and real home-directory
# paths; use it for a source tree that is about to become public.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INCLUDE_UNTRACKED=false
PUBLIC_RELEASE=false
for arg in "$@"; do
  case "$arg" in
    --include-untracked) INCLUDE_UNTRACKED=true ;;
    --public-release) PUBLIC_RELEASE=true ;;
    *) echo "usage: script/public-tree-hygiene.sh [--include-untracked] [--public-release]" >&2; exit 2 ;;
  esac
done
# The environment form of --public-release, kept for older callers.
[[ -z "${NMH_PUBLIC_TREE_STRICT_PLANNING:-}" ]] || PUBLIC_RELEASE=true
command -v rg >/dev/null 2>&1 || { echo "public-tree-hygiene requires ripgrep (rg)" >&2; exit 2; }
cd "$ROOT"
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo "public-tree-hygiene must run inside a git checkout" >&2; exit 2; }

FILES=()
while IFS= read -r file; do FILES+=("$file"); done < <(
  if [[ "$INCLUDE_UNTRACKED" == true ]]; then git ls-files --cached --others --exclude-standard; else git ls-files; fi)
FAILURES=()

# Adds one failure per line of `rg` hits for pattern $1 in the files after $3, with reason $2. One rg reads all of
# them: a process per file cost 10 CPU seconds a run. Only file and line number are kept, so a real leaked secret
# is never echoed to the terminal or the release log.
scan() {
  local pattern="$1" reason="$2" hits file hit scan_status=0
  shift 2
  [[ $# -gt 0 ]] || return 0
  hits="$(mktemp -t nmh-hygiene.XXXXXX)"
  # --null ends each file name with a NUL, so a name may hold a colon. `./` keeps a name from reading as an option.
  # --text reports a hit in a binary file by line too, in the same shape.
  # xargs would hide rg's "no match" (1) behind its own status, so the wrapper maps 1 to 0; an error stays one.
  printf './%s\0' "$@" | xargs -0 /bin/sh -c 'rg -n --text --with-filename --null --no-heading --color never --sort path -e "$0" -- "$@" || [ $? -eq 1 ]' "$pattern" >"$hits" || scan_status=$?
  [[ $scan_status -eq 0 ]] || FAILURES+=("scan for $reason failed (exit $scan_status)")
  while IFS= read -r -d '' file && IFS= read -r hit; do
    FAILURES+=("${file#./}:${hit%%:*}: $reason")
  done <"$hits"
  rm -f "$hits"
}

SECRET_PATTERN='(AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY-----|xox[baprs]-[A-Za-z0-9-]{10,}|gh[pousr]_[A-Za-z0-9_]{30,}|github_pat_[A-Za-z0-9_]{22,}|sk-ant-[A-Za-z0-9_-]{20,}|sk-(proj|svcacct|admin)-[A-Za-z0-9_-]{20,}|sk-[A-Za-z0-9]{32,}|sk_live_[A-Za-z0-9]{20,})'
# Source and test fixtures use synthetic paths; public-facing docs, evidence and state never keep a real one.
HOME_PATH_PATTERN='/(Users|home)/[[:alnum:]_.-]+(/|$)'
SECRET_FILES=() HOME_PATH_FILES=()
for file in "${FILES[@]}"; do
  case "$file" in
    *.DS_Store|.DS_Store) FAILURES+=("$file: Finder metadata must not ship") ;;
    .env|*.env|.env.*|*/.env|*/.env.*) FAILURES+=("$file: environment/secret file must not ship") ;;
    *.p12|*.pfx|*.pem|*.key|*.mobileprovision) FAILURES+=("$file: private signing material must not ship") ;;
    DerivedData/*|dist/*|.build/*|tmp/*|*.xcresult) FAILURES+=("$file: build output must not ship") ;;
    .ai/runs/*) FAILURES+=("$file: local AI run logs must not ship") ;;
  esac
  if [[ "$PUBLIC_RELEASE" == true ]]; then
    case "$file" in
      .planning/*|.codex/*|.cursor/*|.ai/*) FAILURES+=("$file: public source tree must not ship private planning or agent state") ;;
    esac
  fi
  [[ -f "$file" ]] || continue
  case "$file" in
    script/public-tree-hygiene.sh|docs/release.md) ;;
    *) SECRET_FILES+=("$file") ;;
  esac
  if [[ "$PUBLIC_RELEASE" == true ]]; then
    case "$file" in
      Sources/*|Tests/*|Fixtures/*|script/*) ;;
      *) HOME_PATH_FILES+=("$file") ;;
    esac
  fi
done
# The ${array[@]+…} form: bash 3.2 calls an empty array unbound under `set -u`.
scan "$SECRET_PATTERN" "credential-shaped string" ${SECRET_FILES[@]+"${SECRET_FILES[@]}"}
scan "$HOME_PATH_PATTERN" "real home-directory path must not ship in a public source tree" ${HOME_PATH_FILES[@]+"${HOME_PATH_FILES[@]}"}

if [[ ${#FAILURES[@]} -gt 0 ]]; then
  echo "public tree hygiene failed:" >&2
  printf '  %s\n' "${FAILURES[@]}" >&2
  exit 1
fi
echo "public tree hygiene ok (${#FILES[@]} files checked)"
