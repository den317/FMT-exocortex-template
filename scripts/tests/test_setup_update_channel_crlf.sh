#!/usr/bin/env bash
# Regression tests for setup.sh update-channel identity (PR #31, R2/R3):
# trailing CRLF from native Windows Python and from .exocortex.env is normalized
# at the read boundary; embedded CR and invalid characters stay rejected.
# Uses only a temp fixture; never runs setup.sh against a real workspace.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SETUP="$ROOT/setup.sh"
REAL_PY="$(command -v python3 || true)"
if [ -z "$REAL_PY" ]; then echo "FATAL: python3 not found" >&2; exit 2; fi
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/iwe-setup-channel-crlf.XXXXXX")"
cleanup() { rm -rf "$TEST_ROOT"; }
trap cleanup EXIT INT TERM

if [ ! -f "$SETUP" ]; then echo "FATAL: $SETUP not found" >&2; exit 2; fi
BLOCK="$TEST_ROOT/update-channel-block.sh"
sed -n '/^# BEGIN-TESTABLE: update-channel-identity$/,/^# END-TESTABLE: update-channel-identity$/p' "$SETUP" \
  | sed '1d;$d' > "$BLOCK"
if [ ! -s "$BLOCK" ] || ! grep -q '^strip_trailing_cr()' "$BLOCK"; then
  echo "FATAL: update-channel identity block not found in setup.sh" >&2
  exit 2
fi

PASS_COUNT=0
FAIL_COUNT=0
pass() { echo "  ✅ PASS: $*"; PASS_COUNT=$((PASS_COUNT + 1)); }
fail() { echo "  ❌ FAIL: $*" >&2; FAIL_COUNT=$((FAIL_COUNT + 1)); }

make_template() {
  local dir="$1" repo="$2" branch="$3" eol="$4"
  rm -rf "$dir"; mkdir -p "$dir"
  git -C "$dir" init -q -b main 2>/dev/null || git -C "$dir" init -q
  git -C "$dir" remote add origin "https://github.com/${repo}.git"
  "$REAL_PY" - "$dir/update-manifest.json" "$repo" "$branch" "$eol" <<'PY'
import json, sys
path, repo, branch, eol = sys.argv[1:5]
data = {
    "schema_version": 2,
    "version": "0.44.0",
    "source_repo": repo,
    "source_branch": branch,
    "files": [],
    "excluded_paths": [],
    "deprecated_files": [],
}
text = json.dumps(data, ensure_ascii=False, indent=2).replace("\n", "\r\n" if eol == "crlf" else "\n")
text += "\r\n" if eol == "crlf" else "\n"
with open(path, "wb") as fh:
    fh.write(text.encode("utf-8"))
PY
}

write_env() {
  local path="$1" repo="$2" branch="$3" eol="$4"
  if [ "$eol" = "crlf" ]; then
    printf 'IWE_UPDATE_REPO="%s"\r\nIWE_UPDATE_BRANCH="%s"\r\n' "$repo" "$branch" > "$path"
  else
    printf 'IWE_UPDATE_REPO="%s"\nIWE_UPDATE_BRANCH="%s"\n' "$repo" "$branch" > "$path"
  fi
}

write_fake_python() {
  local dir="$1"
  mkdir -p "$dir"
  cat > "$dir/python3" <<'PY'
#!/usr/bin/env bash
out=$("$REAL_PY" "$@")
rc=$?
[ "$rc" -eq 0 ] || exit "$rc"
out="${out%$'\r'}"
if [ "${FAKE_PY_EOL:-lf}" = "crlf" ]; then
  printf '%s\r\n' "$out"
else
  printf '%s\n' "$out"
fi
PY
  chmod +x "$dir/python3"
}

LAST_OUT=""
LAST_RC=0
run_block() {
  local name="$1" template="$2" env_file="$3" fake_eol="$4" env_repo="$5" env_branch="$6"
  local fakepy="$TEST_ROOT/fake-$name"
  write_fake_python "$fakepy"
  local out rc
  out=$(FAKE_PY_EOL="$fake_eol" REAL_PY="$REAL_PY" \
      PATH="$fakepy:$PATH" \
      ENV_FILE="$env_file" TEMPLATE_DIR="$template" WORKSPACE_DIR="$TEST_ROOT/ws" \
      IWE_UPDATE_REPO="$env_repo" IWE_UPDATE_BRANCH="$env_branch" \
      bash -c 'set -e; source "$1"; printf "RESULT_REPO=%s\nRESULT_BRANCH=%s\n" "$UPDATE_REPO" "$UPDATE_BRANCH"' _ "$BLOCK" 2>&1)
  rc=$?
  LAST_OUT="$out"; LAST_RC="$rc"
}

expect_pass() {
  local name="$1" repo="$2" branch="$3"
  if [ "$LAST_RC" -eq 0 ] && printf '%s\n' "$LAST_OUT" | grep -Fqx "RESULT_REPO=$repo" \
     && printf '%s\n' "$LAST_OUT" | grep -Fqx "RESULT_BRANCH=$branch" \
     && ! printf '%s' "$LAST_OUT" | grep -q $'\r'; then
    pass "$name: rc=0 repo=$repo branch=$branch"
  else
    fail "$name: expected success repo=$repo branch=$branch; rc=$LAST_RC out=$(printf '%s' "$LAST_OUT" | tr '\n' '|' | cut -c1-220)"
  fi
}

expect_fail() {
  local name="$1" needle="$2"
  if [ "$LAST_RC" -ne 0 ] && printf '%s' "$LAST_OUT" | grep -Fq "$needle"; then
    pass "$name: rejected with expected message"
  else
    fail "$name: expected failure containing '$needle'; rc=$LAST_RC out=$(printf '%s' "$LAST_OUT" | tr '\n' '|' | cut -c1-220)"
  fi
}

FIX="$TEST_ROOT/fixtures"; mkdir -p "$FIX"
EMPTY_ENV="$FIX/none.env"
REPO="den317/FMT-exocortex-template"

# 1. manifest LF (python output LF) -> PASS
make_template "$FIX/t1" "$REPO" "main" "lf"
run_block t1 "$FIX/t1" "$EMPTY_ENV" "lf" "" ""
expect_pass "manifest LF" "$REPO" "main"

# 2. manifest CRLF (file CRLF + native-Windows-style python CRLF output) -> PASS
make_template "$FIX/t2" "$REPO" "main" "crlf"
run_block t2 "$FIX/t2" "$EMPTY_ENV" "crlf" "" ""
expect_pass "manifest CRLF" "$REPO" "main"

# 3. .exocortex.env LF -> PASS
make_template "$FIX/t3" "$REPO" "main" "lf"
write_env "$FIX/env3" "$REPO" "main" "lf"
run_block t3 "$FIX/t3" "$FIX/env3" "lf" "" ""
expect_pass "env LF" "$REPO" "main"

# 4. .exocortex.env CRLF -> PASS
make_template "$FIX/t4" "$REPO" "main" "lf"
write_env "$FIX/env4" "$REPO" "main" "crlf"
run_block t4 "$FIX/t4" "$FIX/env4" "lf" "" ""
expect_pass "env CRLF" "$REPO" "main"

# 5. repo mismatch -> refuse
make_template "$FIX/t5" "$REPO" "main" "lf"
write_env "$FIX/env5" "other/repo" "main" "lf"
run_block t5 "$FIX/t5" "$FIX/env5" "lf" "" ""
expect_fail "repo mismatch" "conflicts with template identity"

# 6. branch mismatch -> refuse
make_template "$FIX/t6" "$REPO" "main" "lf"
write_env "$FIX/env6" "$REPO" "dev" "lf"
run_block t6 "$FIX/t6" "$FIX/env6" "lf" "" ""
expect_fail "branch mismatch" "conflicts with template identity"

# 7. invalid character inside branch (manifest) -> refuse by branch validator
make_template "$FIX/t7" "$REPO" "main*" "lf"
run_block t7 "$FIX/t7" "$EMPTY_ENV" "lf" "" ""
expect_fail "branch invalid char (*)" "invalid update channel branch"

# 8. embedded CR inside branch (manifest) -> refuse, not normalized away
make_template "$FIX/t8" "$REPO" $'ma\rin' "lf"
run_block t8 "$FIX/t8" "$EMPTY_ENV" "lf" "" ""
expect_fail "branch embedded CR (manifest)" "invalid update channel branch"

# 9. origin subversion (origin differs from manifest identity) -> refuse
make_template "$FIX/t9" "$REPO" "main" "lf"
git -C "$FIX/t9" remote set-url origin "https://github.com/attacker/repo.git"
run_block t9 "$FIX/t9" "$EMPTY_ENV" "lf" "" ""
expect_fail "origin mismatch" "conflicts with template origin"

# 10. embedded CR in .exocortex.env branch -> refuse
make_template "$FIX/t10" "$REPO" "main" "lf"
printf 'IWE_UPDATE_REPO="%s"\nIWE_UPDATE_BRANCH=ma\rin\n' "$REPO" > "$FIX/env10"
run_block t10 "$FIX/t10" "$FIX/env10" "lf" "" ""
expect_fail "branch embedded CR (env)" "conflicts with template identity"

# 11. R3: setup.sh must not recommend the deleted docs/developer/README.md
if grep -Fq 'docs/developer/README.md' "$SETUP"; then
  fail "setup.sh still recommends deleted docs/developer/README.md"
else
  pass "setup.sh has no dead docs/developer/README.md recommendation"
fi

echo
echo "Result: $PASS_COUNT PASS, $FAIL_COUNT FAIL"
[ "$FAIL_COUNT" -eq 0 ]
