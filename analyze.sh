#!/usr/bin/env bash
# analyze.sh — Analyze a captured arduino-capture log file
# Usage: ./analyze.sh entropy.log

set -euo pipefail

if [[ $# -lt 1 ]]; then
    echo "Usage: $0 <logfile>" >&2
    echo "  The log file should be in the format produced by arduino-capture:" >&2
    echo "  <unix_timestamp> <string>" >&2
    echo "  one entry per line." >&2
    exit 1
fi

FILE="$1"
SEP="────────────────────────────────────────────────────"

if [[ ! -f "$FILE" || ! -r "$FILE" ]]; then
    echo "File not found or not readable: $FILE" >&2
    exit 1
fi

FREQ_TMP=""
cleanup() {
    if [[ -n "$FREQ_TMP" ]]; then
        rm -f "$FREQ_TMP"
    fi
}
trap cleanup EXIT

echo "$SEP"
echo "  arduino-capture log analysis: $FILE"
echo "$SEP"

TOTAL=$(awk 'END { print NR + 0 }' < "$FILE")
CLEAN=$(grep -cE '^[0-9]+ [0-9A-Za-z]{16}$' < "$FILE" || true)
CLEAN="${CLEAN:-0}"
NOISE=$(( TOTAL - CLEAN ))

echo "  Total records  : $TOTAL"
echo "  Clean (16-char): $CLEAN"
echo "  Noise/merged   : $NOISE"

if [[ "$CLEAN" -eq 0 ]]; then
    echo ""
    echo "  No clean 16-char strings found. Check device and sketch."
    exit 0
fi

# Extract first and last clean timestamps in a single pass (avoids SIGPIPE under pipefail)
read -r FIRST_TS LAST_TS < <(
    awk '$0 == $1 " " $2 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9A-Za-z]+$/ && length($2) == 16 {
        if (!seen) { first = $1; seen = 1 }
        last = $1
    }
    END { print first, last }' < "$FILE"
)

ELAPSED=$(( LAST_TS - FIRST_TS ))
FIRST_DATE=$(date -u -d "@$FIRST_TS" '+%Y-%m-%d %H:%M:%S UTC' 2>/dev/null \
    || date -u -r "$FIRST_TS" '+%Y-%m-%d %H:%M:%S UTC')
LAST_DATE=$(date -u -d "@$LAST_TS" '+%Y-%m-%d %H:%M:%S UTC' 2>/dev/null \
    || date -u -r "$LAST_TS" '+%Y-%m-%d %H:%M:%S UTC')

echo ""
echo "  Timespan"
echo "  ┌─ first : $FIRST_DATE  ($FIRST_TS)"
echo "  └─ last  : $LAST_DATE  ($LAST_TS)"
if [[ "$ELAPSED" -ge 0 ]]; then
    echo "  Elapsed  : ${ELAPSED}s  (~$(( ELAPSED / 60 ))m $(( ELAPSED % 60 ))s)"
else
    echo "  Elapsed  : ${ELAPSED}s  (warning: non-monotonic timestamps)"
fi

# Rate
if [[ "$ELAPSED" -gt 0 ]]; then
    RATE_INT=$(( CLEAN * 100 / ELAPSED ))
    echo "  Rate     : $(( RATE_INT / 100 )).$(printf '%02d' $(( RATE_INT % 100 ))) strings/sec"
fi

# Entropy
CHARS=$(( CLEAN * 16 ))
ENTROPY_INT=$(( CLEAN * 95 ))
echo ""
echo "  Entropy estimate"
echo "  Characters     : $CHARS"
echo "  Bits (est.)    : ~${ENTROPY_INT}  (assuming 95 bits/string, log2(62^16))"
if [[ "$ELAPSED" -gt 0 ]]; then
    BPS=$(( ENTROPY_INT / ELAPSED ))
    echo "  Bits/sec (est.): ~${BPS}"
fi

# String length distribution
echo ""
echo "  String length distribution:"
awk '{ print length($2) }' < "$FILE" | sort -n | uniq -c \
    | awk '{ printf "    length %3d: %4d occurrences\n", $2, $1 }'

# Character frequency (using private mktemp file, cleaned up via trap)
echo ""
echo "  Character frequency:"
FREQ_TMP=$(mktemp "${TMPDIR:-/tmp}/arduino_capture_freq_XXXXXX.txt")
awk '$0 == $1 " " $2 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9A-Za-z]+$/ && length($2) == 16 { print $2 }' < "$FILE" \
    | fold -w1 | sort | uniq -c | sort -rn \
    | awk '{ print $1, $2 }' > "$FREQ_TMP"

TOTAL_CHARS=$(awk '{ s += $1 } END { print s + 0 }' < "$FREQ_TMP")

echo "  Total chars sampled: $TOTAL_CHARS  (expected uniform across 62)"
EXPECTED=$(( TOTAL_CHARS / 62 ))
echo "  Expected per char (uniform): ~$EXPECTED"
echo ""
echo "  Top 10 most frequent:"
awk -v tot="$TOTAL_CHARS" 'NR <= 10 && tot > 0 {
    printf "    %s: %4d  (%.1f%%)\n", $2, $1, ($1 / tot) * 100
}' < "$FREQ_TMP"
echo ""
echo "  Bottom 10 least frequent:"
tail -n 10 "$FREQ_TMP" | sort -n | awk -v tot="$TOTAL_CHARS" 'tot > 0 {
    printf "    %s: %4d  (%.1f%%)\n", $2, $1, ($1 / tot) * 100
}'

# Sample output (single awk pass avoids grep|head SIGPIPE under pipefail)
echo ""
echo "  Sample strings (first 5 clean):"
awk '$0 == $1 " " $2 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9A-Za-z]+$/ && length($2) == 16 {
    count++
    if (count <= 5) printf "    %s  %s\n", $1, $2
}' < "$FILE"
echo ""
echo "  Sample strings (last 5 clean):"
awk '$0 == $1 " " $2 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9A-Za-z]+$/ && length($2) == 16 { print $1, $2 }' < "$FILE" | tail -n 5 \
    | awk '{ printf "    %s  %s\n", $1, $2 }'

echo "$SEP"
