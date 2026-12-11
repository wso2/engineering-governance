#!/bin/bash
#
# Flags go.mod requirements that a pull request marks "// indirect" although go mod tidy says
# they are direct. validate-go-dependencies.sh only checks direct requirements, so a false
# "// indirect" marker would let a direct dependency skip the registry check.
#
# Run it from a checkout of the pull request's head, in a job with read-only permissions and
# no secrets, because go mod tidy reads the pull request's files. The environment below keeps
# go from running anything the pull request names: GOTOOLCHAIN=local ignores a toolchain line
# in its go.mod, and modules come only from the Go module proxy, never from a VCS host.
#
# Usage: check-go-indirect-markers.sh <BASE_SHA> <HEAD_SHA>

set -euo pipefail
set -f

if [ "$#" -ne 2 ] || [ -z "$1" ] || [ -z "$2" ]; then
  echo "Usage: $0 <BASE_SHA> <HEAD_SHA>" >&2
  exit 2
fi

BASE_SHA=$1
HEAD_SHA=$2

export GOTOOLCHAIN=local
export GOWORK=off
export GOFLAGS=-modcacherw
export GOPROXY=https://proxy.golang.org
export GOVCS='*:off'

SUMMARY=${GITHUB_STEP_SUMMARY:-/dev/null}

# Escapes a message for a workflow command, so text from the pull request can't start another.
escape_command() {
    local s=$1
    s=${s//'%'/'%25'}
    s=${s//$'\r'/'%0D'}
    s=${s//$'\n'/'%0A'}
    printf '%s' "$s"
}

# Shows text from the pull request as inline code in the job summary.
summary_code() {
    printf '`%s`' "$(printf '%s' "$1" | tr -d '`\r\n')"
}

# Fail rather than report "no go.mod files modified" when a commit can't be read.
for sha in "$BASE_SHA" "$HEAD_SHA"; do
    if ! git cat-file -e "$sha^{commit}" 2>/dev/null; then
        echo "::error::Commit $(escape_command "$sha") is not available, so go.mod changes can't be checked."
        exit 2
    fi
done

CHANGED_FILES=$(mktemp)
if ! git -c core.quotepath=off diff --name-only -z "$BASE_SHA" "$HEAD_SHA" > "$CHANGED_FILES"; then
    echo "::error::Could not compare $BASE_SHA and $HEAD_SHA."
    exit 2
fi
CHANGED_GO_MODS=()
while IFS= read -r -d '' changed_file; do
    case "$changed_file" in
        go.mod|*/go.mod) CHANGED_GO_MODS+=("$changed_file") ;;
    esac
done < "$CHANGED_FILES"

if [ "${#CHANGED_GO_MODS[@]}" -eq 0 ]; then
    echo "No go.mod files were modified"
    exit 0
fi

# go mod tidy output carries text from the pull request, so workflow commands are paused
# while it is printed.
STOP_TOKEN=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')

{
    echo "## go.mod // indirect markers"
    echo ""
} >> "$SUMMARY"

FAILED=0

for GO_MOD in "${CHANGED_GO_MODS[@]}"; do
    if [ ! -f "$GO_MOD" ]; then
        continue
    fi

    echo "Checking: $GO_MOD"
    MODULE_DIR=$(dirname -- "$GO_MOD")

    set +e
    TIDY_DIFF=$(cd -- "$MODULE_DIR" && go mod tidy -diff 2>/tmp/tidy.err)
    TIDY_STATUS=$?
    set -e

    if [ "$TIDY_STATUS" -ne 0 ] && [ -z "$TIDY_DIFF" ]; then
        echo "::stop-commands::$STOP_TOKEN"
        cat /tmp/tidy.err
        echo "::$STOP_TOKEN::"
        echo "::error::$(escape_command "go mod tidy failed for $GO_MOD, so its // indirect markers could not be checked. See the log above.")"
        echo "- $(summary_code "$GO_MOD"): ❌ go mod tidy failed, see the job log" >> "$SUMMARY"
        FAILED=1
        continue
    fi

    if [ -z "$TIDY_DIFF" ]; then
        echo "  go.mod is tidy"
        echo "- $(summary_code "$GO_MOD"): ✅ tidy" >> "$SUMMARY"
        continue
    fi

    echo "::stop-commands::$STOP_TOKEN"
    printf '%s\n' "$TIDY_DIFF"
    echo "::$STOP_TOKEN::"

    # Requirements the go.mod marks indirect that tidy keeps as direct ones. A marker counts as
    # indirect the way Go reads it: the comment is "indirect" or starts with "indirect;".
    # Markers already on the base branch fail too: a dependency that was really indirect there
    # can become a direct one in this pull request without the line changing.
    FALSE_INDIRECT=$(printf '%s\n' "$TIDY_DIFF" | awk '
      function is_indirect(line,   c, s) {
        c = index(line, "//")
        if (c == 0) return 0
        s = substr(line, c + 2)
        gsub(/^[ \t]+|[ \t]+$/, "", s)
        return s == "indirect" || substr(s, 1, 9) == "indirect;"
      }
      /^--- / || /^\+\+\+ / { file = $2; next }
      file !~ /go\.mod$/    { next }
      /^-/ && is_indirect($0) {
        line = substr($0, 2); sub(/^[ \t]*require[ \t]+/, "", line); split(line, t, " ")
        if (t[1] != "") marked[t[1]] = t[2]
        next
      }
      /^\+/ && !is_indirect($0) {
        line = substr($0, 2); sub(/^[ \t]*require[ \t]+/, "", line)
        if (split(line, t, " ") >= 2) direct[t[1]] = 1
      }
      END { for (m in marked) if (m in direct) print m, marked[m] }
    ' | sort)

    if [ -n "$FALSE_INDIRECT" ]; then
        FAILED=1
        echo "- $(summary_code "$GO_MOD"): ❌ marked // indirect but used directly:" >> "$SUMMARY"
        while IFS= read -r dep; do
            echo "::error::$(escape_command "$GO_MOD: $dep is marked // indirect, but the module imports it directly. Run go mod tidy to remove the marker so the dependency is validated against the registry.")"
            echo "  - $(summary_code "$dep")" >> "$SUMMARY"
        done <<< "$FALSE_INDIRECT"
    else
        echo "- $(summary_code "$GO_MOD"): ✅ no false // indirect markers (go mod tidy would still change other lines)" >> "$SUMMARY"
    fi
done

if [ "$FAILED" -ne 0 ]; then
    echo "❌ // indirect check failed"
    exit 1
fi

echo "✅ No false // indirect markers"
