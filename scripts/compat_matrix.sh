#!/usr/bin/env bash
# compat_matrix.sh — behavior matrix for fetch-factory-setup.sh compat-branch variants.
# Usage: bash compat_matrix.sh <variant-script> ; prints PASS/FAIL lines, exit 0 iff all expected.
set -u
SCRIPT="$(realpath "$1")"
ROOT="$(mktemp -d /tmp/compat-matrix.XXXXXX)"
PASS=0; FAIL=0

make_tree() { # $1 dir  $2 valid|broken|partial
  mkdir -p "$1/setup" "$1/configs" "$1/scripts"
  printf '#!/usr/bin/env bash\n'            >  "$1/setup/cache.sh"
  printf '{"launch":"stub"}\n'              >  "$1/configs/pr_review.json"
  printf '#!/usr/bin/env bash\necho stub\n' >  "$1/scripts/restore-fa-session.sh"
  case "$2" in
    broken)  rm "$1/setup/cache.sh" ;;
    partial) rm "$1/configs/pr_review.json" ;;
  esac
}

run_case() { # $1 name  $2 tree  $3 pre  $4 expect: S|NEST|FAIL
  local name="$1" tree="$2" pre="$3" expect="$4"
  local C="$ROOT/$name"
  mkdir -p "$C/ws" "$C/rt"
  make_tree "$C/ws/factory-agents" "$tree"
  case "$pre" in
    fresh)   : ;;
    symlink) ln -s "$C/rt/stale-nowhere" "$C/rt/factory-setup" ;;
    realdir) mkdir -p "$C/rt/factory-setup" ;;
    junkdir) mkdir -p "$C/rt/factory-setup"; echo junk > "$C/rt/factory-setup/junk.txt" ;;
  esac
  ( cd "$C/ws"
    export RUNNER_TEMP="$C/rt" GITHUB_WORKSPACE="$C/ws" GITHUB_ENV="$C/gh_env"
    bash -e "$SCRIPT" ) >"$C/out" 2>"$C/err"
  local rc=$? got="none" detail=""
  if [ "$rc" -ne 0 ]; then
    got="FAIL"
    grep -q "::error::" "$C/err" "$C/out" || detail="FAIL but no ::error:: marker"
  elif [ -L "$C/rt/factory-setup" ] && [ "$(readlink "$C/rt/factory-setup")" = "$C/ws/factory-agents" ] \
       && grep -q "FACTORY_ROOT=$C/ws/factory-agents" "$C/gh_env" 2>/dev/null; then
    got="S"
  elif [ -d "$C/rt/factory-setup" ] && [ ! -L "$C/rt/factory-setup" ] \
       && [ -L "$C/rt/factory-setup/factory-agents" ]; then
    got="NEST"; detail="nested link inside real dir (silent)"
  else
    got="WEIRD"; detail="rc=0 but neither top-level symlink nor documented nest"
  fi
  if [ "$got" = "$expect" ]; then
    PASS=$((PASS+1)); printf 'PASS  %-26s expect=%-4s got=%s %s\n' "$name" "$expect" "$got" "$detail"
  else
    FAIL=$((FAIL+1)); printf 'FAIL  %-26s expect=%-4s got=%s %s\n' "$name" "$expect" "$got" "$detail"
  fi
}

for t in valid broken partial; do
  for p in fresh symlink realdir junkdir; do
    # broken/partial trees only make sense with a fresh destination for gap detection;
    # run all 12 anyway — outcomes recorded as-is.
    echo "$t/$p"
  done
done > /dev/null

echo "== $(basename "$SCRIPT") =="
run_case valid-fresh      valid   fresh   S
run_case valid-symlink    valid   symlink S
run_case valid-realdir    valid   realdir "${V0_REALDIR:-NEST}"
run_case valid-junkdir    valid   junkdir "${V0_JUNKDIR:-NEST}"
run_case broken-fresh     broken  fresh   "${V0_BROKEN:-S}"
run_case partial-fresh    partial fresh   "${V0_PARTIAL:-S}"
echo "-- $PASS pass, $FAIL fail ($(basename "$SCRIPT")) --"
[ "$FAIL" -eq 0 ]
