#!/usr/bin/env bash
# tests/test_analyze.sh — Offline unit test suite for analyze.sh, demo.sh, and CLI
# Runs entirely offline using an isolated mktemp -d workspace.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ANALYZE="$SCRIPT_DIR/analyze.sh"
DEMO="$SCRIPT_DIR/demo.sh"
BIN="$SCRIPT_DIR/zig-out/bin/arduino-capture"

TMPDIR_WORK=$(mktemp -d "${TMPDIR:-/tmp}/ac_unit_tests_XXXXXX")
trap 'rm -rf "${TMPDIR_WORK:-}"' EXIT

PASS=0
FAIL=0

assert_eq() {
    local desc="$1" expected="$2" actual="$3"
    if [[ "$expected" == "$actual" ]]; then
        echo "PASS: $desc"
        PASS=$(( PASS + 1 ))
    else
        echo "FAIL: $desc (expected='$expected', actual='$actual')" >&2
        FAIL=$(( FAIL + 1 ))
    fi
}

assert_contains() {
    local desc="$1" needle="$2" haystack="$3"
    if grep -qF -- "$needle" <<< "$haystack"; then
        echo "PASS: $desc"
        PASS=$(( PASS + 1 ))
    else
        echo "FAIL: $desc (expected output to contain: '$needle')" >&2
        FAIL=$(( FAIL + 1 ))
    fi
}

assert_rc() {
    local desc="$1" expected_rc="$2"
    shift 2
    set +e
    "$@" >/dev/null 2>&1
    local rc=$?
    set -e
    if [[ "$rc" -eq "$expected_rc" ]]; then
        echo "PASS: $desc (rc=$rc)"
        PASS=$(( PASS + 1 ))
    else
        echo "FAIL: $desc (expected rc=$expected_rc, got rc=$rc)" >&2
        FAIL=$(( FAIL + 1 ))
    fi
}

# ── Test 1: Mixed clean + noise records ───────────────────────────────────────
MIXED="$TMPDIR_WORK/mixed.log"
cat > "$MIXED" <<'EOF'
1700000000 short
1700000010 AbCdEf0123456789
1700000015 mergedstringtoolong123456
1700000020 9876543210ZyXwVu
1700000030 0123456789abcdef
badlinewithouttimestamp
EOF

OUT=$("$ANALYZE" "$MIXED")
assert_contains "mixed: total records is 6" "Total records  : 6" "$OUT"
assert_contains "mixed: clean count is 3" "Clean (16-char): 3" "$OUT"
assert_contains "mixed: noise count is 3" "Noise/merged   : 3" "$OUT"
assert_contains "mixed: elapsed is 20s" "Elapsed  : 20s  (~0m 20s)" "$OUT"
assert_contains "mixed: UTC date matches epoch 1700000010" "2023-11-14 22:13:30 UTC" "$OUT"
assert_contains "mixed: rate is 0.15 strings/sec" "Rate     : 0.15 strings/sec" "$OUT"
assert_contains "mixed: total chars is 48" "Characters     : 48" "$OUT"
assert_contains "mixed: entropy estimate is ~285" "Bits (est.)    : ~285" "$OUT"

# ── Test 2: All-noise file (previously crashed on grep -c double-zero) ────────
NOISE_ONLY="$TMPDIR_WORK/noise_only.log"
cat > "$NOISE_ONLY" <<'EOF'
1700000000 too_short
1700000001 way_too_long_string_here
garbage
EOF

OUT=$("$ANALYZE" "$NOISE_ONLY")
assert_contains "noise-only: total is 3" "Total records  : 3" "$OUT"
assert_contains "noise-only: clean is 0" "Clean (16-char): 0" "$OUT"
assert_contains "noise-only: noise is 3" "Noise/merged   : 3" "$OUT"
assert_contains "noise-only: prints helpful message" "No clean 16-char strings found." "$OUT"

# ── Test 3: Empty file (0 bytes) ──────────────────────────────────────────────
EMPTY="$TMPDIR_WORK/empty.log"
: > "$EMPTY"

OUT=$("$ANALYZE" "$EMPTY")
assert_contains "empty: total is 0" "Total records  : 0" "$OUT"
assert_contains "empty: clean is 0" "Clean (16-char): 0" "$OUT"
assert_contains "empty: noise is 0" "Noise/merged   : 0" "$OUT"

# ── Test 4: Single clean line (ELAPSED == 0, no trailing newline) ─────────────
SINGLE="$TMPDIR_WORK/single.log"
printf '1700000000 AAAAAAAAAAAAAAAA' > "$SINGLE"

OUT=$("$ANALYZE" "$SINGLE")
assert_contains "single no-newline: total is 1" "Total records  : 1" "$OUT"
assert_contains "single no-newline: clean is 1" "Clean (16-char): 1" "$OUT"
assert_contains "single no-newline: noise is 0 (not -1)" "Noise/merged   : 0" "$OUT"
assert_contains "single no-newline: elapsed is 0s" "Elapsed  : 0s" "$OUT"

# ── Test 5: Large log file (>2500 lines — verifies no pipefail+head SIGPIPE) ──
LARGE="$TMPDIR_WORK/large.log"
awk 'BEGIN {
    for (i = 0; i < 2500; i++) {
        printf "%d AbCdEf0123456789\n", 1700000000 + i
    }
}' > "$LARGE"

OUT=$("$ANALYZE" "$LARGE")
assert_contains "large file: total is 2500" "Total records  : 2500" "$OUT"
assert_contains "large file: clean is 2500" "Clean (16-char): 2500" "$OUT"
assert_contains "large file: elapsed is 2499s" "Elapsed  : 2499s" "$OUT"

# ── Test 6: Non-monotonic timestamps handled safely ───────────────────────────
NONMONO="$TMPDIR_WORK/nonmono.log"
cat > "$NONMONO" <<'EOF'
1700000100 AbCdEf0123456789
1700000050 9876543210ZyXwVu
EOF

OUT=$("$ANALYZE" "$NONMONO")
assert_contains "non-monotonic: warns instead of negative m/s" "warning: non-monotonic timestamps" "$OUT"

# ── Test 7: Filename with spaces and leading dash / equals sign ───────────────
WEIRD_SPACE="$TMPDIR_WORK/my capture file.log"
cp "$MIXED" "$WEIRD_SPACE"
OUT=$("$ANALYZE" "$WEIRD_SPACE")
assert_contains "filename with spaces works" "Clean (16-char): 3" "$OUT"

WEIRD_DASH="$TMPDIR_WORK/-dash=name.log"
cp "$MIXED" "$WEIRD_DASH"
OUT=$(cd "$TMPDIR_WORK" && "$ANALYZE" "-dash=name.log")
assert_contains "filename with leading dash and equals works" "Clean (16-char): 3" "$OUT"

# ── Test 8: No predictable /tmp/_ac_freq.txt file created ─────────────────────
rm -f /tmp/_ac_freq.txt
"$ANALYZE" "$MIXED" >/dev/null
if [[ ! -e /tmp/_ac_freq.txt ]]; then
    echo "PASS: analyze.sh does not create predictable /tmp/_ac_freq.txt"
    PASS=$(( PASS + 1 ))
else
    echo "FAIL: /tmp/_ac_freq.txt was created" >&2
    FAIL=$(( FAIL + 1 ))
fi

# ── Test 9: Error exit codes on invalid inputs ────────────────────────────────
assert_rc "analyze.sh exits 1 with no args" 1 "$ANALYZE"
assert_rc "analyze.sh exits 1 on missing file" 1 "$ANALYZE" "$TMPDIR_WORK/does_not_exist.log"
assert_rc "demo.sh exits 1 on non-numeric duration" 1 "$DEMO" "abc"
assert_rc "demo.sh exits 1 on zero duration" 1 "$DEMO" "0"
assert_rc "demo.sh exits 1 on negative duration" 1 "$DEMO" "-5"

# ── Test 10: Compiled binary offline CLI checks ───────────────────────────────
if [[ -x "$BIN" ]]; then
    assert_rc "binary --help exits 0" 0 "$BIN" --help
    # Verify failed device open does NOT create a stray log file
    STRAY_LOG="$TMPDIR_WORK/should_not_exist.log"
    set +e
    "$BIN" --device "$TMPDIR_WORK/no_such_tty" "$STRAY_LOG" >/dev/null 2>&1
    BIN_RC=$?
    set -e
    if [[ "$BIN_RC" -ne 0 && ! -e "$STRAY_LOG" ]]; then
        echo "PASS: binary does not leave stray log file when device open fails"
        PASS=$(( PASS + 1 ))
    else
        echo "FAIL: binary rc=$BIN_RC or stray log file exists" >&2
        FAIL=$(( FAIL + 1 ))
    fi
fi

echo ""
echo "Summary: $PASS passed, $FAIL failed"
if [[ "$FAIL" -gt 0 ]]; then
    exit 1
fi
exit 0
