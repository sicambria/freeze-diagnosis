#!/bin/bash
# Sensitive data detector — run before commit to prevent leaking personal/device identifiers
# Usage: tests/check-sensitive.sh [files...]
#   If no files given, checks all tracked files (git ls-files).
#   Exits 0 if clean, 1 if sensitive data found.

set -euo pipefail

RED='\033[0;31m'
YELLOW='\033[0;33m'
NC='\033[0m' # No Color

FILES=()
if [ $# -gt 0 ]; then
    FILES=("$@")
else
    mapfile -t FILES < <(git ls-files 2>/dev/null || true)
fi

found=0
tmpfile=$(mktemp)
trap 'rm -f "$tmpfile"' EXIT

# Deduplicate files: skip symlinks, non-existent, directories
declare -A seen
filtered=()
for f in "${FILES[@]}"; do
    [ -f "$f" ] || continue
    [ -L "$f" ] && continue
    [ -n "${seen[$f]:-}" ] && continue
    seen[$f]=1
    filtered+=("$f")
done

# This script is scanned like every other file, except that lines carrying the
# marker comment "scanner-pattern" (the regex definitions below, which would
# otherwise match themselves) are blanked in a temporary copy first. A token
# or username added anywhere else in this file is still caught. Line numbers
# are preserved.
scan_dir=$(mktemp -d)
trap 'rm -f "$tmpfile"; rm -rf "$scan_dir"' EXIT
declare -A scan_of
n=0
for f in "${filtered[@]}"; do
    if [[ "$f" == tests/check-sensitive.sh || "$f" == */tests/check-sensitive.sh ]]; then
        n=$((n + 1))
        sed 's/^.*scanner-pattern.*$//' -- "$f" > "$scan_dir/self$n"
        scan_of[$f]="$scan_dir/self$n"
    fi
done
# real_path FILE -> path to hand to grep
real_path() { echo "${scan_of[$1]:-$1}"; }
# relabel FILE TEXT -> TEXT with the temp-copy path mapped back to FILE
relabel() { local sp; sp=$(real_path "$1"); echo "${2//"$sp:"/"$1:"}"; }

# check_pattern LABEL REGEX [SEVERITY] [GREP_FLAGS] [EXCLUDE_REGEX]
#   GREP_FLAGS defaults to -E; pass -iE for case-insensitive matching.
#   EXCLUDE_REGEX, if given, drops matches whose matched text satisfies it
#   (the text is matched as ":<match>" because grep -o output is
#   "file:line:match").
# grep -I skips binary files itself; text in any encoding (Latin-1 included)
# is scanned.
check_pattern() {
    local label="$1"
    local pattern="$2"
    local severity="${3:-HIGH}"
    local flags="${4:--E}"
    local exclude="${5:-}"
    local matches

    for f in "${filtered[@]}"; do
        if [ -n "$exclude" ]; then
            matches=$(grep -nHIo"${flags#-}" -e "$pattern" -- "$(real_path "$f")" 2>/dev/null | grep -vE -- "$exclude" || true)
        else
            matches=$(grep -nHI"${flags#-}" -e "$pattern" -- "$(real_path "$f")" 2>/dev/null || true)
        fi
        if [ -n "$matches" ]; then
            matches=$(relabel "$f" "$matches")
            echo -e "${RED}[${severity}] ${label}${NC}"
            echo "$matches" | while IFS= read -r line; do
                echo "   $line"
            done
            found=1
        fi
    done
}

echo "=== Sensitive data scan ==="
echo ""

# ---- UUID / boot IDs ----
PAT_UUID='[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'  # scanner-pattern
check_pattern \
    "UUID / boot ID (kernel boot_id, looks like a machine identifier)" \
    "$PAT_UUID" \
    HIGH -iE

# ---- MAC addresses ----
PAT_MAC='([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}'  # scanner-pattern
check_pattern \
    "MAC address" \
    "$PAT_MAC"

# ---- Public IPv4 (exclude private ranges, loopback, docs) ----
PAT_IPV4='([0-9]{1,3}\.){3}[0-9]{1,3}'  # scanner-pattern
PAT_IPV4_OK=':(0\.|10\.|127\.|169\.254\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.|192\.0\.2\.|198\.51\.100\.|203\.0\.113\.|255\.)'  # scanner-pattern
check_pattern \
    "Public IPv4 address" \
    "$PAT_IPV4" \
    "MEDIUM" -E \
    "$PAT_IPV4_OK"

# ---- IPv6 (public-looking) ----
PAT_IPV6='([0-9a-fA-F]{1,4}:){3,7}[0-9a-fA-F]{1,4}'  # scanner-pattern
check_pattern \
    "IPv6 address" \
    "$PAT_IPV6" \
    "MEDIUM"

# ---- Real usernames (from /etc/passwd, but skip known-safe tokens) ----
# Collect real usernames on this system
if [ -r /etc/passwd ]; then
    real_users=$(awk -F: '{ if ($3 >= 1000 && $3 < 65534) print $1 }' /etc/passwd | sort -u || true)
    for user in $real_users; do
        [ "$user" = "nobody" ] && continue
        [ ${#user} -lt 4 ] && continue  # skip short names (too many false positives)
        for f in "${filtered[@]}"; do
            matches=$(grep -nHIE -e "(^|[^a-zA-Z0-9_.-])${user}([^a-zA-Z0-9_.-]|\$)" -- "$(real_path "$f")" 2>/dev/null || true)
            if [ -n "$matches" ]; then
                matches=$(relabel "$f" "$matches")
                echo -e "${RED}[HIGH] Real local username '${user}' found${NC}"
                echo "$matches" | while IFS= read -r line; do
                    echo "   $line"
                done
                found=1
            fi
        done
    done
fi

# ---- SSH private keys ----
PAT_SSHKEY='BEGIN (RSA|DSA|EC|OPENSSH) PRIVATE KEY'  # scanner-pattern
check_pattern \
    "SSH private key" \
    "$PAT_SSHKEY"

# ---- API keys / tokens (common patterns) ----
PAT_APIKEY='[a-z0-9_]*(token|key|secret|password)[a-z0-9_]*["'"'"']?\s*[:=]\s*["'"'"']?[A-Za-z0-9+/=_-]{20,}'  # scanner-pattern
check_pattern \
    "Possible API key/token (hex string >= 32 chars as a value)" \
    "$PAT_APIKEY" \
    HIGH -iE

# ---- Well-known credential prefixes ----
PAT_PROVIDER='(gh[pousr]_|github_pat_)[A-Za-z0-9_]{20,}|sk-[A-Za-z0-9_-]{20,}|xox[abeoprs]-[A-Za-z0-9-]{10,}'  # scanner-pattern
PAT_AWS='(AKIA|ASIA)[0-9A-Z]{16}'  # scanner-pattern
check_pattern \
    "Provider token (GitHub/OpenAI/Slack style prefix)" \
    "$PAT_PROVIDER"
check_pattern \
    "AWS access key ID" \
    "$PAT_AWS"

# ---- GPG private keys ----
PAT_GPG='BEGIN PGP PRIVATE KEY BLOCK'  # scanner-pattern
check_pattern \
    "GPG private key" \
    "$PAT_GPG"

# ---- JWT tokens ----
PAT_JWT='eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}'  # scanner-pattern
check_pattern \
    "JWT token" \
    "$PAT_JWT"

echo ""
if [ $found -eq 0 ]; then
    echo "No sensitive data found."
    exit 0
else
    echo -e "${RED}Sensitive data found — commit blocked.${NC}"
    echo "Review the matches above. If they are intentional examples, update check-sensitive.sh to skip them."
    exit 1
fi
