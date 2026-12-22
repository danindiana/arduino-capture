#!/usr/bin/env bash
# demo.sh — Live demo of arduino-capture
# Usage:
#   ./demo.sh              capture for 60s, print to terminal
#   ./demo.sh 120          capture for 120s
#   ./demo.sh 60 out.log   capture for 60s, save to log, analyze at end

set -euo pipefail

DURATION="${1:-60}"
LOGFILE="${2:-}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN="$SCRIPT_DIR/zig-out/bin/arduino-capture"
DEVICE="${ARDUINO_DEVICE:-/dev/ttyACM0}"
SEP="────────────────────────────────────────────────────"

# ── preflight ────────────────────────────────────────────────────────────────

if [[ ! "$DURATION" =~ ^[1-9][0-9]*$ ]]; then
    echo "Invalid duration: '$DURATION' (must be a positive integer in seconds)" >&2
    echo "Usage: $0 [duration_seconds] [logfile]" >&2
    exit 1
fi

if [[ ! -x "$BIN" ]]; then
    echo "Binary not found: $BIN" >&2
    echo "Run 'zig build' first." >&2
    exit 1
fi

if [[ ! -c "$DEVICE" ]]; then
    echo "Device not found: $DEVICE" >&2
    echo "Check that the Arduino is plugged in." >&2
    exit 1
fi

if ! groups | grep -qw dialout; then
    echo "WARNING: user $(whoami) is not in the dialout group." >&2
    echo "  Run: sudo usermod -aG dialout \$USER  (then log out/in)" >&2
fi

# ── header ───────────────────────────────────────────────────────────────────

echo "$SEP"
echo "  arduino-capture — hardware entropy demo"
echo "$SEP"
echo "  Device : $DEVICE"
echo "  Binary : $BIN"
echo "  Capture: ${DURATION}s"
[[ -n "$LOGFILE" ]] && echo "  Logfile: $LOGFILE"
echo "$SEP"
echo ""
echo "  NOTE: ~40s cold-start before clean output appears."
echo "        The Arduino entropy pool needs to fill before"
echo "        the sketch emits valid 16-char strings."
echo ""
echo "  Capturing — Ctrl+C to stop early..."
echo "$SEP"
echo ""

# ── capture ──────────────────────────────────────────────────────────────────

START_TS=$(date +%s)
TMPLOG=$(mktemp "${TMPDIR:-/tmp}/arduino_capture_XXXXXX.txt")
trap 'rm -f "${TMPLOG:-}"' EXIT

CMD=("$BIN" --device "$DEVICE")
if [[ -n "$LOGFILE" ]]; then
    CMD+=(-- "$LOGFILE")
fi

timeout "$DURATION" "${CMD[@]}" 2>/dev/null | tee "$TMPLOG" || true

END_TS=$(date +%s)
ELAPSED=$(( END_TS - START_TS ))

# ── analysis ─────────────────────────────────────────────────────────────────

echo ""
echo "$SEP"
echo "  SUMMARY  (${ELAPSED}s elapsed)"
echo "$SEP"

TOTAL=$(awk 'END { print NR + 0 }' < "$TMPLOG")
CLEAN=$(grep -cE '^[0-9]+ [0-9A-Za-z]{16}$' < "$TMPLOG" || true)
CLEAN="${CLEAN:-0}"
NOISE=$(( TOTAL - CLEAN ))

echo "  Total records  : $TOTAL"
echo "  Clean (16-char): $CLEAN"
echo "  Noise/merged   : $NOISE  (cold-start artifacts)"

if [[ "$CLEAN" -gt 0 ]]; then
    CHARS=$(( CLEAN * 16 ))
    # entropy: log2(62^16) = 16 * log2(62) ≈ 16 * 5.954 = 95.27 bits
    ENTROPY_INT=$(( CLEAN * 95 ))

    echo "  Characters     : $CHARS"
    echo "  Entropy (est.) : ~${ENTROPY_INT} bits  (~95 bits/string)"
    if [[ "$ELAPSED" -gt 0 ]]; then
        RATE_INT=$(( CLEAN * 100 / ELAPSED ))
        echo "  Rate           : ${RATE_INT}  strings/100s  (~$(( RATE_INT / 100 )).$(printf '%02d' $(( RATE_INT % 100 ))) strings/sec)"
    fi

    echo ""
    echo "  Character frequency (top 10):"
    awk '$0 == $1 " " $2 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9A-Za-z]+$/ && length($2) == 16 { print $2 }' < "$TMPLOG" \
        | fold -w1 | sort | uniq -c | sort -rn \
        | awk 'NR <= 10 { printf "    %4d × %s\n", $1, $2 }'

    echo ""
    echo "  Last 5 strings:"
    awk '$0 == $1 " " $2 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9A-Za-z]+$/ && length($2) == 16 { print $1, $2 }' < "$TMPLOG" \
        | tail -n 5 | awk '{ printf "    %s  %s\n", $1, $2 }'
fi

echo "$SEP"
echo ""
