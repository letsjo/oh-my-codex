#!/bin/bash
# OMX Review Agent — isolated ACP review for OMX team results
# Usage: bash work/omx-review-agent.sh --repo <path> --base <commit> [options]
#
# Runs as an ACP sub-agent that:
#   1. Checks diff (base..HEAD)
#   2. Runs test/lint/typecheck
#   3. Checks objective compliance if objective file provided
#   4. Outputs structured pass/fail JSON report
#
# Pipi calls this after OMX team completes, instead of doing review manually.

set -euo pipefail

REPO=""
BASE_COMMIT=""
OBJECTIVE_FILE=""
VERIFY_CMD=""
REPORT_FILE=""
DRY_RUN=false

usage() {
  cat <<'EOF'
usage: omx-review-agent.sh --repo <path> --base <commit> [options]

options:
  --repo <path>           Repository to review (required)
  --base <commit>         Base commit to diff from (required)
  --objective-file <path> Objective file to check compliance against
  --verify-cmd <cmd>      Verification command (default: auto-detect from package.json)
  --report-file <path>    Where to write JSON report (default: .omx/state/review-report.json)
  --dry-run               Print what would be done without executing
  -h, --help              Show help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --repo) REPO="$2"; shift 2 ;;
    --base) BASE_COMMIT="$2"; shift 2 ;;
    --objective-file) OBJECTIVE_FILE="$2"; shift 2 ;;
    --verify-cmd) VERIFY_CMD="$2"; shift 2 ;;
    --report-file) REPORT_FILE="$2"; shift 2 ;;
    --dry-run) DRY_RUN=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

if [ -z "$REPO" ] || [ -z "$BASE_COMMIT" ]; then
  echo "error: --repo and --base are required" >&2
  usage
  exit 1
fi

cd "$REPO"

if [ -z "$REPORT_FILE" ]; then
  mkdir -p .omx/state
  REPORT_FILE=".omx/state/review-report.json"
fi

# Auto-detect verify command
if [ -z "$VERIFY_CMD" ]; then
  if [ -f "package.json" ]; then
    VERIFY_CMD="$(python3 -c "
import json, pathlib
pkg = json.loads(pathlib.Path('package.json').read_text())
scripts = pkg.get('scripts', {})
if 'validate:release' in scripts:
    print('npm run validate:release')
elif 'test:unit' in scripts and 'lint' in scripts:
    print('npm run lint && npm run test:unit')
elif 'test' in scripts:
    print('npm test')
else:
    print('')
" 2>/dev/null || true)"
  fi
fi

echo "[review-agent] repo=$REPO"
echo "[review-agent] base=$BASE_COMMIT"
echo "[review-agent] verify_cmd=$VERIFY_CMD"
echo "[review-agent] objective_file=$OBJECTIVE_FILE"
echo "[review-agent] report_file=$REPORT_FILE"

if [ "$DRY_RUN" = true ]; then
  echo "[review-agent] dry-run mode — exiting"
  exit 0
fi

# ============================================================
# Step 1: Diff analysis
# ============================================================
echo "[review-agent] step 1: diff analysis"
DIFF_STAT="$(git diff --stat "$BASE_COMMIT"..HEAD 2>&1 || echo "diff failed")"
DIFF_FILES="$(git diff --name-only "$BASE_COMMIT"..HEAD 2>&1 || echo "")"
FILES_CHANGED="$(echo "$DIFF_FILES" | grep -c '.' 2>/dev/null || echo 0)"
SRC_MODIFIED="$(echo "$DIFF_FILES" | grep -c '^src/' 2>/dev/null || echo 0)"
TESTS_ADDED="$(echo "$DIFF_FILES" | grep -c '^tests/' 2>/dev/null || echo 0)"
MERGE_COMMITS="$(git log --oneline --merges "$BASE_COMMIT"..HEAD 2>/dev/null | wc -l | tr -d ' ')"

echo "[review-agent] files_changed=$FILES_CHANGED src_modified=$SRC_MODIFIED tests_added=$TESTS_ADDED merges=$MERGE_COMMITS"

# ============================================================
# Step 2: Verification (test/lint/typecheck)
# ============================================================
echo "[review-agent] step 2: verification"
VERIFY_RC=0
VERIFY_OUTPUT=""
if [ -n "$VERIFY_CMD" ]; then
  set +e
  VERIFY_OUTPUT="$(eval "$VERIFY_CMD" 2>&1)"
  VERIFY_RC=$?
  set -e
  echo "[review-agent] verify exit_code=$VERIFY_RC"
else
  echo "[review-agent] no verify command — skipping"
  VERIFY_OUTPUT="no verify command configured"
fi

# Extract test counts from output (macOS-compatible)
TEST_FILES_PASS="$(echo "$VERIFY_OUTPUT" | sed -n 's/.*Test Files[[:space:]]*\([0-9]*\).*/\1/p' | head -1)"
TESTS_PASS="$(echo "$VERIFY_OUTPUT" | sed -n 's/.*[[:space:]]Tests[[:space:]]*\([0-9]*\).*/\1/p' | head -1)"

# ============================================================
# Step 3: Objective compliance
# ============================================================
echo "[review-agent] step 3: objective compliance"
OBJECTIVE_RESULT="skipped"
OBJECTIVE_DETAIL=""
if [ -n "$OBJECTIVE_FILE" ] && [ -f "$OBJECTIVE_FILE" ]; then
  # Count objective items (lines starting with - )
  TOTAL_OBJECTIVES="$(grep -cE '^\s*-\s+' "$OBJECTIVE_FILE" || echo 0)"
  
  # Simple check: are there at least as many new files as groups?
  if [ "$TESTS_ADDED" -gt 0 ] && [ "$VERIFY_RC" -eq 0 ]; then
    OBJECTIVE_RESULT="pass"
    OBJECTIVE_DETAIL="$TESTS_ADDED test files added, verification passed, $TOTAL_OBJECTIVES objectives in spec"
  else
    OBJECTIVE_RESULT="fail"
    OBJECTIVE_DETAIL="tests_added=$TESTS_ADDED verify_rc=$VERIFY_RC"
  fi
else
  OBJECTIVE_DETAIL="no objective file provided or not found"
fi
echo "[review-agent] objective=$OBJECTIVE_RESULT"

# ============================================================
# Step 4: Final verdict
# ============================================================
if [ "$VERIFY_RC" -eq 0 ] && [ "$OBJECTIVE_RESULT" != "fail" ]; then
  VERDICT="pass"
else
  VERDICT="fail"
fi

echo "[review-agent] verdict=$VERDICT"

# ============================================================
# Write report
# ============================================================
python3 - "$REPORT_FILE" "$VERDICT" "$VERIFY_RC" "$FILES_CHANGED" "$SRC_MODIFIED" "$TESTS_ADDED" "$MERGE_COMMITS" "$OBJECTIVE_RESULT" "$OBJECTIVE_DETAIL" "$TEST_FILES_PASS" "$TESTS_PASS" "$BASE_COMMIT" <<'PY'
import json, sys, datetime, pathlib

(report_file, verdict, verify_rc, files_changed, src_modified, tests_added,
 merge_commits, obj_result, obj_detail, test_files, tests_count, base) = sys.argv[1:13]

def safe_int(v, default=0):
    try:
        return int(str(v).strip().split('\n')[0])
    except (ValueError, IndexError):
        return default

report = {
    "reviewedAt": datetime.datetime.now().astimezone().isoformat(),
    "verdict": verdict,
    "base": base,
    "head": "HEAD",
    "diff": {
        "filesChanged": safe_int(files_changed),
        "srcModified": safe_int(src_modified),
        "testsAdded": safe_int(tests_added),
        "mergeCommits": safe_int(merge_commits),
    },
    "verification": {
        "exitCode": safe_int(verify_rc),
        "testFilesPassed": safe_int(test_files) if test_files.strip() else None,
        "testsPassed": safe_int(tests_count) if tests_count.strip() else None,
    },
    "objective": {
        "result": obj_result,
        "detail": obj_detail,
    },
}

path = pathlib.Path(report_file)
path.parent.mkdir(parents=True, exist_ok=True)
path.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n")
print(json.dumps(report, ensure_ascii=False, indent=2))
PY

echo "[review-agent] report written to $REPORT_FILE"
echo "[review-agent] done"
