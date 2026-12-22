#!/bin/bash

set -euo pipefail
# Disable globbing so unquoted module names from the PR never expand to file names
set -f

YQ_VERSION="v4.44.3"
if ! command -v yq >/dev/null 2>&1; then
  echo "Installing yq ${YQ_VERSION}..."
  mkdir -p "$HOME/.local/bin"
  wget -qO "$HOME/.local/bin/yq" "https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}/yq_linux_amd64"
  chmod +x "$HOME/.local/bin/yq"
  export PATH="$HOME/.local/bin:$PATH"
fi

BASE_SHA=$1
HEAD_SHA=$2
APPROVED_LIST=$3
REQUIRED_SCOPE=$4

if [ "$#" -ne 4 ] || [ -z "$BASE_SHA" ] || [ -z "$HEAD_SHA" ] || [ -z "$APPROVED_LIST" ] || [ -z "$REQUIRED_SCOPE" ]; then
  echo "Usage: $0 <BASE_SHA> <HEAD_SHA> <APPROVED_LIST> <REQUIRED_SCOPE>" >&2
  exit 2
fi

# Fail rather than report "no go.mod files modified" when a commit can't be read.
for sha in "$BASE_SHA" "$HEAD_SHA"; do
  if ! git cat-file -e "$sha^{commit}" 2>/dev/null; then
    echo "Commit $sha is not available, so go.mod changes can't be validated." >&2
    exit 2
  fi
done

if [ ! -s "$APPROVED_LIST" ]; then
  echo "Approved dependency registry not found or empty: $APPROVED_LIST" >&2
  exit 2
fi
if ! yq eval '.dependencies | length' "$APPROVED_LIST" >/dev/null 2>&1; then
  echo "Approved dependency registry is not valid YAML/schema: $APPROVED_LIST" >&2
  exit 2
fi

echo "======================================"
echo "Go Dependency Validation"
echo "======================================"
echo "Base SHA: $BASE_SHA"
echo "Head SHA: $HEAD_SHA"
echo "Approved list: $APPROVED_LIST"
echo "Required scope: $REQUIRED_SCOPE"
echo ""

check_version_constraint() {
    local version=$1
    local constraint=$2

    if [[ "$constraint" == "pseudo" ]]; then
        if [[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+-[0-9]{14}-[a-f0-9]{12}$ || \
              "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+-(0|[0-9A-Za-z-]+\.0)\.[0-9]{14}-[a-f0-9]{12}$ ]]; then
            return 0
        else
            return 1
        fi
    fi

    if [[ "$constraint" == "*" ]]; then
        return 0
    fi

    local version_clean="${version#v}"

    if [[ "$constraint" =~ \  ]]; then
        IFS=' ' read -ra CONSTRAINTS <<< "$constraint"
        for c in "${CONSTRAINTS[@]}"; do
            if ! check_single_constraint "$version_clean" "$c"; then
                return 1
            fi
        done
        return 0
    else
        check_single_constraint "$version_clean" "$constraint"
    fi
}

# Prints -1, 0 or 1 as $1 is lower than, equal to or higher than $2 by semantic version precedence:
# a prerelease ranks below its release, and build metadata (such as +incompatible) is ignored.
compare_semver() {
    local a="${1%%+*}" b="${2%%+*}"
    local a_core="${a%%-*}" b_core="${b%%-*}"
    local a_pre="" b_pre=""
    [[ "$a" == *-* ]] && a_pre="${a#*-}"
    [[ "$b" == *-* ]] && b_pre="${b#*-}"
    if ! [[ "$a_core" =~ ^[0-9]+(\.[0-9]+){0,2}$ && "$b_core" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
        return 1
    fi

    local -a a_parts b_parts
    IFS=. read -ra a_parts <<< "$a_core"
    IFS=. read -ra b_parts <<< "$b_core"
    local i
    for i in 0 1 2; do
        local x="${a_parts[i]:-0}" y="${b_parts[i]:-0}"
        if ((10#$x < 10#$y)); then echo -1; return; fi
        if ((10#$x > 10#$y)); then echo 1; return; fi
    done

    if [ "$a_pre" = "$b_pre" ]; then echo 0; return; fi
    if [ -z "$a_pre" ]; then echo 1; return; fi
    if [ -z "$b_pre" ]; then echo -1; return; fi

    local -a a_ids b_ids
    IFS=. read -ra a_ids <<< "$a_pre"
    IFS=. read -ra b_ids <<< "$b_pre"
    local n=${#a_ids[@]}
    ((${#b_ids[@]} > n)) && n=${#b_ids[@]}
    for ((i = 0; i < n; i++)); do
        if ((i >= ${#a_ids[@]})); then echo -1; return; fi
        if ((i >= ${#b_ids[@]})); then echo 1; return; fi
        local x="${a_ids[i]}" y="${b_ids[i]}"
        [ "$x" = "$y" ] && continue
        if [[ "$x" =~ ^[0-9]+$ && "$y" =~ ^[0-9]+$ ]]; then
            if ((10#$x < 10#$y)); then echo -1; else echo 1; fi
        elif [[ "$x" =~ ^[0-9]+$ ]]; then
            echo -1
        elif [[ "$y" =~ ^[0-9]+$ ]]; then
            echo 1
        elif [[ "$x" < "$y" ]]; then
            echo -1
        else
            echo 1
        fi
        return
    done
    echo 0
}

check_single_constraint() {
    local version=$1
    local constraint=$2

    if [[ "$constraint" =~ ^(\>\=|\<\=|\>|\<|=)v?(.+)$ ]]; then
        local operator="${BASH_REMATCH[1]}"
        local constraint_version="${BASH_REMATCH[2]}"
    else
        echo "Invalid constraint format: $constraint" >&2
        return 1
    fi

    local cmp
    if ! cmp=$(compare_semver "$version" "$constraint_version"); then
        echo "Invalid version: $version against $constraint" >&2
        return 1
    fi

    case "$operator" in
        ">=")
            [ "$cmp" -ge 0 ]
            ;;
        "<=")
            [ "$cmp" -le 0 ]
            ;;
        ">")
            [ "$cmp" -gt 0 ]
            ;;
        "<")
            [ "$cmp" -lt 0 ]
            ;;
        "=")
            [ "$version" = "$constraint_version" ]
            ;;
        *)
            echo "Unknown operator: $operator" >&2
            return 1
            ;;
    esac
}

# Pass the module name via strenv, never inside the yq expression.
registry_query() {
    local module=$1
    local query=$2
    MODULE_NAME="$module" yq eval ".dependencies[] | select(.module == strenv(MODULE_NAME)) | ${query}" "$APPROVED_LIST"
}

# Prints the module and version that each replace directive points to, so a replacement is
# validated like a require. A replacement with no version is a local directory and is skipped.
extract_replace_targets() {
    awk '
      function target(line,   t, n) {
        sub(/\/\/.*/, "", line)
        if (index(line, "=>") == 0) return
        n = split(substr(line, index(line, "=>") + 2), t, " ")
        if (n >= 2) print t[1], t[2]
      }
      $1=="replace" && $2=="(" { in_replace=1; next }
      in_replace && $1==")"    { in_replace=0; next }
      $1=="replace"            { target($0); next }
      in_replace               { target($0) }
    ' "$1"
}

# Prints every "module version" pair a go.mod uses directly: its direct requirements and its
# replace targets. A module can appear at more than one version, for example when a versioned
# replace no longer matches its requirement, so each pair is kept and validated.
#
# A requirement is indirect the way Go reads it: its comment is "indirect" or starts with
# "indirect;". Any other comment, such as "// indirect see issue", leaves it direct.
extract_deps() {
    {
        extract_replace_targets "$1"
        awk '
          function is_indirect(line,   c, s) {
            c = index(line, "//")
            if (c == 0) return 0
            s = substr(line, c + 2)
            gsub(/^[ \t]+|[ \t]+$/, "", s)
            return s == "indirect" || substr(s, 1, 9) == "indirect;"
          }
          $1=="require" && $2=="(" { in_require=1; next }
          in_require && $1==")"   { in_require=0; next }
          $1=="require" && $2!="(" && !is_indirect($0) { print $2, $3; next }
          in_require && !is_indirect($0) { print $1, $2 }
        ' "$1"
    } | sort -u
}

# go.mod paths are read NUL-separated with quoting off, so a path with spaces or non-ASCII
# characters is processed instead of skipped. A failed git command stops the script.
list_go_mods() {
    local listing
    listing=$(mktemp)
    if ! "$@" > "$listing"; then
        echo "Could not list files: $*" >&2
        exit 2
    fi
    while IFS= read -r -d '' file; do
        case "$file" in
            go.mod|*/go.mod) printf '%s\0' "$file" ;;
        esac
    done < "$listing"
}

ALL_GO_MODS=$(mktemp)
list_go_mods git -c core.quotepath=off ls-tree -r -z --name-only "$HEAD_SHA" > "$ALL_GO_MODS"
INTERNAL_MODULES=""
while IFS= read -r -d '' gomod_file; do
    module_path=$(git show "$HEAD_SHA:$gomod_file" 2>/dev/null | awk '$1=="module" {print $2; exit}')
    if [ -n "$module_path" ]; then
        INTERNAL_MODULES="$INTERNAL_MODULES"$'\n'"$module_path"
    fi
done < "$ALL_GO_MODS"
INTERNAL_MODULES=$(echo "$INTERNAL_MODULES" | sed '/^$/d')

if [ -n "$INTERNAL_MODULES" ]; then
    echo "Internal modules (will be skipped):"
    echo "$INTERNAL_MODULES"
    echo ""
fi

CHANGED_GO_MOD_LIST=$(mktemp)
list_go_mods git -c core.quotepath=off diff --name-only -z "$BASE_SHA" "$HEAD_SHA" > "$CHANGED_GO_MOD_LIST"
CHANGED_GO_MODS=()
while IFS= read -r -d '' gomod_file; do
    CHANGED_GO_MODS+=("$gomod_file")
done < "$CHANGED_GO_MOD_LIST"

if [ "${#CHANGED_GO_MODS[@]}" -eq 0 ]; then
    echo "No go.mod files were modified"
    exit 0
fi

echo "Changed go.mod files:"
printf '%s\n' "${CHANGED_GO_MODS[@]}"
echo ""

: > /tmp/new_deps.txt
: > /tmp/updated_deps.txt
: > /tmp/unapproved_deps.txt
: > /tmp/validated_deps.txt
: > /tmp/all_deps_status.txt

for GO_MOD in "${CHANGED_GO_MODS[@]}"; do
    echo "Processing: $GO_MOD"
    echo "----------------------------------------"

    git show "$BASE_SHA:$GO_MOD" > /tmp/go.mod.old 2>/dev/null || touch /tmp/go.mod.old
    git show "$HEAD_SHA:$GO_MOD" > /tmp/go.mod.new 2>/dev/null || continue

    extract_deps /tmp/go.mod.old > /tmp/deps.old
    extract_deps /tmp/go.mod.new > /tmp/deps.new

    # Pairs that are new in this go.mod. A module that wasn't used at all before is new; a new
    # version of a module that was already used is an update.
    comm -13 /tmp/deps.old /tmp/deps.new > /tmp/deps.changed
    awk 'FILENAME == ARGV[1] {old[$1]=1; next} !($1 in old)' /tmp/deps.old /tmp/deps.changed > /tmp/deps.added
    awk 'FILENAME == ARGV[1] {old[$1]=1; next} ($1 in old)' /tmp/deps.old /tmp/deps.changed > /tmp/deps.updated

    while read -r MODULE VERSION <&3; do
        if [ -n "$INTERNAL_MODULES" ] && printf '%s\n' "$INTERNAL_MODULES" | grep -Fxq "$MODULE"; then
            echo "SKIPPED (internal): $MODULE $VERSION"
            echo "SKIPPED|$MODULE|$VERSION|Internal module from same repository" >> /tmp/all_deps_status.txt
            continue
        fi

        echo "NEW: $MODULE $VERSION" | tee -a /tmp/new_deps.txt

        APPROVED_VERSIONS=$(registry_query "$MODULE" '.versions[].version' 2>/dev/null || echo "")

        if [ -z "$APPROVED_VERSIONS" ]; then
            echo "  ❌ NOT APPROVED: Module not in approved list" | tee -a /tmp/unapproved_deps.txt
            echo "$MODULE $VERSION - Module not in approved list" >> /tmp/unapproved_deps.txt
            echo "UNAPPROVED|$MODULE|$VERSION|Module not found in dependency registry" >> /tmp/all_deps_status.txt
        else
            MATCH_FOUND=false

            VERSION_COUNT=$(registry_query "$MODULE" '.versions | length' 2>/dev/null || echo "0")

            for ((i=0; i<VERSION_COUNT; i++)); do
                CONSTRAINT=$(registry_query "$MODULE" ".versions[$i].version" 2>/dev/null)

                if check_version_constraint "$VERSION" "$CONSTRAINT"; then
                    ALLOWED_SCOPES=$(registry_query "$MODULE" ".versions[$i].allowed_scopes[]" 2>/dev/null || echo "")

                    if printf '%s\n' "$ALLOWED_SCOPES" | grep -Fxq '*' || \
                       printf '%s\n' "$ALLOWED_SCOPES" | grep -Fxq "$REQUIRED_SCOPE"; then
                        MATCH_FOUND=true
                        echo "  ✅ APPROVED: Matches constraint $CONSTRAINT with valid scope"
                        echo "$MODULE $VERSION - Approved (constraint: $CONSTRAINT)" >> /tmp/validated_deps.txt
                        echo "APPROVED|$MODULE|$VERSION|Approved (constraint: $CONSTRAINT)" >> /tmp/all_deps_status.txt
                        break
                    else
                        MATCH_FOUND=true
                        SCOPES_LIST=$(echo "$ALLOWED_SCOPES" | tr '\n' ',' | sed 's/,$//' | sed 's/,/, /g')
                        echo "  ❌ SCOPE MISMATCH: Version matches but scope restriction does not allow $REQUIRED_SCOPE usage"
                        echo "$MODULE $VERSION - Scope mismatch (allowed scopes: $ALLOWED_SCOPES)" >> /tmp/unapproved_deps.txt
                        echo "UNAPPROVED|$MODULE|$VERSION|Scope mismatch - allowed scopes: [$SCOPES_LIST], but '$REQUIRED_SCOPE' scope is required" >> /tmp/all_deps_status.txt
                        break
                    fi
                fi
            done

            if [ "$MATCH_FOUND" = false ]; then
                CONSTRAINTS_LIST=$(echo "$APPROVED_VERSIONS" | tr '\n' ',' | sed 's/,$//' | sed 's/,/, /g')
                echo "  ❌ NOT APPROVED: Version $VERSION does not match any approved constraint"
                echo "$MODULE $VERSION - Version does not match approved constraints: $APPROVED_VERSIONS" >> /tmp/unapproved_deps.txt
                echo "UNAPPROVED|$MODULE|$VERSION|Version constraint not met - approved versions: [$CONSTRAINTS_LIST]" >> /tmp/all_deps_status.txt
            fi
        fi
    done 3< /tmp/deps.added

    while read -r MODULE NEW_VERSION <&3; do
        OLD_VERSION=$(awk -v module="$MODULE" '$1==module {printf "%s%s", sep, $2; sep=", "}' /tmp/deps.old)

        if [ "$OLD_VERSION" != "$NEW_VERSION" ]; then
            if [ -n "$INTERNAL_MODULES" ] && printf '%s\n' "$INTERNAL_MODULES" | grep -Fxq "$MODULE"; then
                echo "SKIPPED (internal): $MODULE $OLD_VERSION -> $NEW_VERSION"
                echo "SKIPPED|$MODULE|$NEW_VERSION (was $OLD_VERSION)|Internal module from same repository" >> /tmp/all_deps_status.txt
                continue
            fi

            echo "UPDATED: $MODULE $OLD_VERSION -> $NEW_VERSION" | tee -a /tmp/updated_deps.txt

            APPROVED_VERSIONS=$(registry_query "$MODULE" '.versions[].version' 2>/dev/null || echo "")

            if [ -z "$APPROVED_VERSIONS" ]; then
                echo "  ❌ NOT APPROVED: Module not in approved list"
                echo "$MODULE $NEW_VERSION - Module not in approved list" >> /tmp/unapproved_deps.txt
                echo "UNAPPROVED|$MODULE|$NEW_VERSION (was $OLD_VERSION)|Module not found in dependency registry" >> /tmp/all_deps_status.txt
            else
                MATCH_FOUND=false

                VERSION_COUNT=$(registry_query "$MODULE" '.versions | length' 2>/dev/null || echo "0")

                for ((i=0; i<VERSION_COUNT; i++)); do
                    CONSTRAINT=$(registry_query "$MODULE" ".versions[$i].version" 2>/dev/null)

                    if check_version_constraint "$NEW_VERSION" "$CONSTRAINT"; then
                        ALLOWED_SCOPES=$(registry_query "$MODULE" ".versions[$i].allowed_scopes[]" 2>/dev/null || echo "")

                        if printf '%s\n' "$ALLOWED_SCOPES" | grep -Fxq '*' || \
                           printf '%s\n' "$ALLOWED_SCOPES" | grep -Fxq "$REQUIRED_SCOPE"; then
                            MATCH_FOUND=true
                            echo "  ✅ APPROVED: Matches constraint $CONSTRAINT with valid scope"
                            echo "$MODULE $OLD_VERSION -> $NEW_VERSION - Approved (constraint: $CONSTRAINT)" >> /tmp/validated_deps.txt
                            echo "APPROVED|$MODULE|$NEW_VERSION (was $OLD_VERSION)|Approved (constraint: $CONSTRAINT)" >> /tmp/all_deps_status.txt
                            break
                        else
                            MATCH_FOUND=true
                            SCOPES_LIST=$(echo "$ALLOWED_SCOPES" | tr '\n' ',' | sed 's/,$//' | sed 's/,/, /g')
                            echo "  ❌ SCOPE MISMATCH: Version matches but scope restriction does not allow $REQUIRED_SCOPE usage"
                            echo "$MODULE $NEW_VERSION - Scope mismatch (allowed scopes: $ALLOWED_SCOPES)" >> /tmp/unapproved_deps.txt
                            echo "UNAPPROVED|$MODULE|$NEW_VERSION (was $OLD_VERSION)|Scope mismatch - allowed scopes: [$SCOPES_LIST], but '$REQUIRED_SCOPE' scope is required" >> /tmp/all_deps_status.txt
                            break
                        fi
                    fi
                done

                if [ "$MATCH_FOUND" = false ]; then
                    CONSTRAINTS_LIST=$(echo "$APPROVED_VERSIONS" | tr '\n' ',' | sed 's/,$//' | sed 's/,/, /g')
                    echo "  ❌ NOT APPROVED: Version $NEW_VERSION does not match any approved constraint"
                    echo "$MODULE $NEW_VERSION - Version does not match approved constraints: $APPROVED_VERSIONS" >> /tmp/unapproved_deps.txt
                    echo "UNAPPROVED|$MODULE|$NEW_VERSION (was $OLD_VERSION)|Version constraint not met - approved versions: [$CONSTRAINTS_LIST]" >> /tmp/all_deps_status.txt
                fi
            fi
        fi
    done 3< /tmp/deps.updated

    echo ""
done

echo "======================================"
echo "Validation Summary"
echo "======================================"

NEW_COUNT=$(wc -l < /tmp/new_deps.txt | tr -d ' ')
UPDATED_COUNT=$(wc -l < /tmp/updated_deps.txt | tr -d ' ')
UNAPPROVED_COUNT=$(wc -l < /tmp/unapproved_deps.txt | tr -d ' ')

echo "New dependencies: $NEW_COUNT"
echo "Updated dependencies: $UPDATED_COUNT"
echo "Unapproved dependencies: $UNAPPROVED_COUNT"
echo ""

if [ "$UNAPPROVED_COUNT" -gt 0 ]; then
    echo "❌ VALIDATION FAILED"
    echo ""
    echo "Unapproved dependencies found:"
    cat /tmp/unapproved_deps.txt
    exit 1
else
    echo "✅ VALIDATION PASSED"
    echo "All dependencies are approved!"
    exit 0
fi
