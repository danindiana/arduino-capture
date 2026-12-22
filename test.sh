#!/usr/bin/env bash
# test.sh — arduino-capture test suite
# Usage:
#   ./test.sh                              run all tests (requires live Arduino)
#   ./test.sh --offline                    skip live-device tests
#   ./test.sh --device /dev/ttyACM1        override device path
#   LIVE_TEST_SECS=90 ./test.sh            extend live capture window (default: 30)
#
# Prints PASS / FAIL / SKIP for each test case.
# Exits 0 if all run tests pass, 1 if any fail.

set -uo pipefail

# ── configuration ─────────────────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN="$SCRIPT_DIR/zig-out/bin/arduino-capture"
ANALYZE="$SCRIPT_DIR/analyze.sh"
DEMO="$SCRIPT_DIR/demo.sh"
SAMPLE="$SCRIPT_DIR/sample_output.txt"
DEVICE="${ARDUINO_DEVICE:-/dev/ttyACM0}"
LIVE_TEST_SECS="${LIVE_TEST_SECS:-30}"
MIN_STRINGS="${MIN_STRINGS:-3}"
OFFLINE=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --offline)
            OFFLINE=1
            shift
            ;;
        --device)
            if [[ $# -lt 2 || -z "$2" ]]; then
                echo "Error: --device requires a device path argument" >&2
                exit 2
            fi
            DEVICE="$2"
            shift 2
            ;;
        -h|--help)
            echo "Usage: $0 [--offline] [--device <path>]"
            exit 0
            ;;
        *)
            echo "Error: unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

TMPDIR_TEST=$(mktemp -d "${TMPDIR:-/tmp}/arduino_capture_test_XXXXXX")
trap 'rm -rf "${TMPDIR_TEST:-}"' EXIT

# ── helpers ───────────────────────────────────────────────────────────────────

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

pass() { echo "PASS: $*"; (( PASS_COUNT++ )) || true; }
fail() { echo "FAIL: $*"; (( FAIL_COUNT++ )) || true; }
skip() { echo "SKIP: $* (offline mode)"; (( SKIP_COUNT++ )) || true; }

require_live() {
    if [[ "$OFFLINE" -eq 1 ]]; then skip "$1"; return 1; fi
    return 0
}

SEP="────────────────────────────────────────────────────"

echo "$SEP"
echo "  arduino-capture test suite"
echo "  Binary : $BIN"
echo "  Device : $DEVICE"
echo "  Offline: $OFFLINE"
[[ "$OFFLINE" -eq 0 ]] && \
    echo "  NOTE: cold-start takes ~40s; live tests use ${LIVE_TEST_SECS}s window"
echo "$SEP"
echo ""

# ── 1. binary and scripts exist ───────────────────────────────────────────────

T="binary exists at zig-out/bin/arduino-capture"
if [[ -f "$BIN" ]]; then pass "$T"; else fail "$T"; fi

T="binary is executable"
if [[ -x "$BIN" ]]; then pass "$T"; else fail "$T"; fi

T="analyze.sh exists and is executable"
if [[ -x "$ANALYZE" ]]; then pass "$T"; else fail "$T"; fi

T="demo.sh exists and is executable"
if [[ -x "$DEMO" ]]; then pass "$T"; else fail "$T"; fi

T="sample_output.txt exists and is non-empty"
if [[ -s "$SAMPLE" ]]; then pass "$T"; else fail "$T"; fi

# ── 2. sample_output.txt format ───────────────────────────────────────────────

T="sample_output.txt: all lines match expected format"
if [[ -s "$SAMPLE" ]]; then
    TOTAL=$(awk 'END { print NR + 0 }' < "$SAMPLE")
    CLEAN=$(grep -cE '^[0-9]+ [0-9A-Za-z]{16}$' < "$SAMPLE" || true)
    CLEAN="${CLEAN:-0}"
    if [[ "$CLEAN" -eq "$TOTAL" && "$TOTAL" -gt 0 ]]; then
        pass "$T ($TOTAL lines)"
    else
        fail "$T — $CLEAN/$TOTAL matched; check sample_output.txt"
    fi
else
    fail "$T — file missing or empty"
fi

# ── 3. demo.sh preflight: missing binary (isolated temp copy, non-destructive)

T="demo.sh exits non-zero when binary is missing"
if [[ -f "$DEMO" ]]; then
    ISO_DIR="$TMPDIR_TEST/demo_nobin"
    mkdir -p "$ISO_DIR"
    cp "$DEMO" "$ISO_DIR/demo.sh"
    set +e; bash "$ISO_DIR/demo.sh" 1 >/dev/null 2>&1; RC=$?; set -e
    if [[ "$RC" -ne 0 ]]; then
        pass "$T (rc=$RC)"
    else
        fail "$T — expected non-zero, got 0"
    fi
else
    fail "$T — demo.sh missing"
fi

# ── 4. demo.sh preflight: wrong device ────────────────────────────────────────

T="demo.sh exits non-zero when device is absent"
set +e
ARDUINO_DEVICE="$TMPDIR_TEST/nonexistent_tty" bash "$DEMO" 1 >/dev/null 2>&1
RC=$?
set -e
if [[ "$RC" -ne 0 ]]; then
    pass "$T (rc=$RC)"
else
    fail "$T — expected non-zero"
fi

# ── 5. stderr / stdout separation ─────────────────────────────────────────────

T="status messages go to stderr, data to stdout"
if [[ ! -c "$DEVICE" ]]; then
    # Device absent: program should fail-open on stderr, nothing on stdout
    SO="$TMPDIR_TEST/so_5"; SE="$TMPDIR_TEST/se_5"
    set +e; "$BIN" --device "$DEVICE" >"$SO" 2>"$SE"; RC=$?; set -e
    SO_BYTES=$(wc -c < "$SO")
    SE_MSG=$(grep -c "Failed to open" < "$SE" 2>/dev/null || true)
    SE_MSG="${SE_MSG:-0}"
    if [[ "$RC" -ne 0 && "$SE_MSG" -gt 0 && "$SO_BYTES" -eq 0 ]]; then
        pass "$T (error on stderr, nothing on stdout)"
    else
        fail "$T — rc=$RC se_msg=$SE_MSG so_bytes=$SO_BYTES"
    fi
else
    # Device present: run briefly, verify startup banner is on stderr
    SO="$TMPDIR_TEST/so_5"; SE="$TMPDIR_TEST/se_5"
    set +e; timeout 3 "$BIN" --device "$DEVICE" >"$SO" 2>"$SE" || true; set -e
    SE_OK=$(grep -c "Capturing from" < "$SE" 2>/dev/null || true)
    SE_OK="${SE_OK:-0}"
    SO_LINES=$(awk 'END { print NR + 0 }' < "$SO")
    if [[ "$SE_OK" -gt 0 ]]; then
        pass "$T (startup on stderr; stdout had $SO_LINES lines)"
    else
        fail "$T — startup message not found on stderr"
    fi
fi

# ── 6. file logging: append, not truncate ────────────────────────────────────

T="file logging appends (does not truncate existing content)"
if require_live "$T"; then
    if [[ -c "$DEVICE" && -x "$BIN" ]]; then
        LOGFILE="$TMPDIR_TEST/log_6.txt"
        echo "SENTINEL_MUST_SURVIVE" > "$LOGFILE"
        PRE=$(wc -c < "$LOGFILE")
        set +e; timeout 5 "$BIN" --device "$DEVICE" "$LOGFILE" 2>/dev/null || true; set -e
        POST=$(wc -c < "$LOGFILE")
        SENTINEL=$(grep -c "SENTINEL_MUST_SURVIVE" < "$LOGFILE" || true)
        SENTINEL="${SENTINEL:-0}"
        if [[ "$SENTINEL" -gt 0 && "$POST" -ge "$PRE" ]]; then
            pass "$T (grew $PRE→$POST bytes, sentinel intact)"
        else
            fail "$T — sentinel=$SENTINEL pre=$PRE post=$POST"
        fi
    else
        fail "$T — device $DEVICE absent or binary not executable"
    fi
fi

# ── 7. live capture: program produces output ──────────────────────────────────

CAPTURE_TMP=""
T="live capture produces output in ${LIVE_TEST_SECS}s"
if require_live "$T"; then
    if [[ -c "$DEVICE" && -x "$BIN" ]]; then
        CAPTURE_TMP="$TMPDIR_TEST/live_7.txt"
        echo "  (running ${LIVE_TEST_SECS}s capture; cold-start ~40s is normal)" >&2
        set +e; timeout "$LIVE_TEST_SECS" "$BIN" --device "$DEVICE" 2>/dev/null > "$CAPTURE_TMP" || true; set -e
        LINE_COUNT=$(awk 'END { print NR + 0 }' < "$CAPTURE_TMP")
        if [[ "$LINE_COUNT" -gt 0 ]]; then
            pass "$T ($LINE_COUNT lines)"
        else
            fail "$T — no output; is Arduino running Generate_Alphanumeric?"
        fi
    else
        fail "$T — device $DEVICE absent or binary not executable"
    fi
fi

# ── 8. output format validation ───────────────────────────────────────────────

T="output format: clean lines match '^[0-9]+ [0-9A-Za-z]{16}$'"
if require_live "$T"; then
    if [[ -n "$CAPTURE_TMP" && -s "$CAPTURE_TMP" ]]; then
        TOTAL=$(awk 'END { print NR + 0 }' < "$CAPTURE_TMP")
        CLEAN=$(grep -cE '^[0-9]+ [0-9A-Za-z]{16}$' < "$CAPTURE_TMP" || true)
        CLEAN="${CLEAN:-0}"
        NOISE=$(( TOTAL - CLEAN ))
        if [[ "$CLEAN" -gt 0 ]]; then
            pass "$T ($CLEAN/$TOTAL clean; $NOISE noise from cold-start expected)"
        else
            fail "$T — 0/$TOTAL matched; check sketch and baud rate"
        fi
    else
        fail "$T — no capture data (live capture failed or skipped)"
    fi
fi

# ── 9. rate check ─────────────────────────────────────────────────────────────

T="rate: at least $MIN_STRINGS clean strings in ${LIVE_TEST_SECS}s"
if require_live "$T"; then
    if [[ -c "$DEVICE" && -x "$BIN" ]]; then
        RATE_TMP="$TMPDIR_TEST/rate_9.txt"
        set +e; timeout "$LIVE_TEST_SECS" "$BIN" --device "$DEVICE" 2>/dev/null > "$RATE_TMP" || true; set -e
        CLEAN=$(grep -cE '^[0-9]+ [0-9A-Za-z]{16}$' < "$RATE_TMP" || true)
        CLEAN="${CLEAN:-0}"
        if [[ "$CLEAN" -ge "$MIN_STRINGS" ]]; then
            pass "$T ($CLEAN clean strings)"
        else
            fail "$T — $CLEAN/$MIN_STRINGS clean strings in ${LIVE_TEST_SECS}s" \
                "(hint: set LIVE_TEST_SECS=90 to clear cold-start)"
        fi
    else
        fail "$T — device $DEVICE absent or binary not executable"
    fi
fi

# ── 10. log file grows over consecutive runs ──────────────────────────────────

T="log file grows across consecutive program runs"
if require_live "$T"; then
    if [[ -c "$DEVICE" && -x "$BIN" ]]; then
        GROWFILE="$TMPDIR_TEST/grow_10.txt"
        set +e
        timeout 4 "$BIN" --device "$DEVICE" "$GROWFILE" 2>/dev/null || true
        SIZE_A=$(wc -c < "$GROWFILE")
        timeout 4 "$BIN" --device "$DEVICE" "$GROWFILE" 2>/dev/null || true
        SIZE_B=$(wc -c < "$GROWFILE")
        set -e
        if [[ "$SIZE_B" -gt "$SIZE_A" ]]; then
            pass "$T (grew $SIZE_A→$SIZE_B bytes)"
        elif [[ "$SIZE_A" -eq 0 ]]; then
            fail "$T — file still 0 bytes after 8s (still in cold-start?)"
        else
            fail "$T — no growth: before=$SIZE_A after=$SIZE_B"
        fi
    else
        fail "$T — device $DEVICE absent or binary not executable"
    fi
fi

# ── 11. stdout only contains data lines (no status mixed in) ─────────────────

T="live device: stdout contains only data lines (no status mixed in)"
if require_live "$T"; then
    if [[ -c "$DEVICE" && -x "$BIN" ]]; then
        SO="$TMPDIR_TEST/so_11"; SE="$TMPDIR_TEST/se_11"
        set +e; timeout 5 "$BIN" --device "$DEVICE" >"$SO" 2>"$SE" || true; set -e
        SO_LINES=$(awk 'END { print NR + 0 }' < "$SO")
        # Any line on stdout that is non-empty must match the data format
        BAD=$(grep -cvE '^([0-9]+ [0-9A-Za-z]+)?$' < "$SO" 2>/dev/null || true)
        BAD="${BAD:-0}"
        SE_DATA=$(grep -cE '^[0-9]+ [0-9A-Za-z]{16}$' < "$SE" 2>/dev/null || true)
        SE_DATA="${SE_DATA:-0}"
        if [[ "$BAD" -eq 0 && "$SE_DATA" -eq 0 ]]; then
            pass "$T (stdout=$SO_LINES lines, all valid; no data on stderr)"
        else
            fail "$T — bad_stdout=$BAD data_on_stderr=$SE_DATA"
        fi
    else
        fail "$T — device $DEVICE absent or binary not executable"
    fi
fi

# ── 12. analyze.sh correctness ────────────────────────────────────────────────

T="analyze.sh exits 0 on sample_output.txt"
if [[ -x "$ANALYZE" && -s "$SAMPLE" ]]; then
    set +e; OUTPUT=$(bash "$ANALYZE" "$SAMPLE" 2>&1); RC=$?; set -e
    if [[ "$RC" -eq 0 ]]; then
        pass "$T"
    else
        fail "$T (rc=$RC)"
        echo "  $OUTPUT" >&2
    fi
else
    fail "$T — analyze.sh or sample_output.txt missing"
fi

T="analyze.sh reports correct clean count"
if [[ -x "$ANALYZE" && -s "$SAMPLE" ]]; then
    EXPECTED=$(grep -cE '^[0-9]+ [0-9A-Za-z]{16}$' < "$SAMPLE" || true)
    EXPECTED="${EXPECTED:-0}"
    set +e; OUTPUT=$(bash "$ANALYZE" "$SAMPLE" 2>&1); set -e
    REPORTED=$(awk -F':' '/Clean \(16-char\):/ { gsub(/[[:space:]]/, "", $2); print $2; exit }' <<< "$OUTPUT")
    REPORTED="${REPORTED:--1}"
    if [[ "$REPORTED" -eq "$EXPECTED" ]]; then
        pass "$T (reported $REPORTED)"
    else
        fail "$T — reported $REPORTED, expected $EXPECTED"
    fi
else
    fail "$T — prerequisites missing"
fi

T="analyze.sh output contains entropy estimate"
if [[ -x "$ANALYZE" && -s "$SAMPLE" ]]; then
    set +e; OUTPUT=$(bash "$ANALYZE" "$SAMPLE" 2>&1); set -e
    if grep -qE 'Bits \(est\.\).*[0-9]+' <<< "$OUTPUT"; then
        pass "$T"
    else
        fail "$T — entropy line not found in output"
    fi
else
    fail "$T — prerequisites missing"
fi

T="analyze.sh exits non-zero for missing file"
set +e; bash "$ANALYZE" "$TMPDIR_TEST/no_such_file" 2>/dev/null; RC=$?; set -e
if [[ "$RC" -ne 0 ]]; then
    pass "$T (rc=$RC)"
else
    fail "$T — expected non-zero"
fi

T="analyze.sh exits non-zero with no arguments"
set +e; bash "$ANALYZE" 2>/dev/null; RC=$?; set -e
if [[ "$RC" -ne 0 ]]; then
    pass "$T (rc=$RC)"
else
    fail "$T — expected non-zero"
fi

# ── summary ───────────────────────────────────────────────────────────────────

echo ""
echo "$SEP"
TOTAL=$(( PASS_COUNT + FAIL_COUNT + SKIP_COUNT ))
echo "  $PASS_COUNT passed  |  $FAIL_COUNT failed  |  $SKIP_COUNT skipped  ($TOTAL total)"
[[ "$OFFLINE" -eq 1 ]] && echo "  (offline mode: live-device tests skipped)"
echo "$SEP"
echo ""

if [[ "$FAIL_COUNT" -gt 0 ]]; then
    exit 1
fi
exit 0
