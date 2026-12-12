#!/usr/bin/env bash
# check-platform-name.sh: fail if the old platform name is left anywhere it is not allowed.
#
# The platform is named `bjj-platform` ("BJJ Platform" in prose). BJJ Éire is one
# organisation on it, and its own values (name, slug, bjjeire.com, contact email)
# are tenant data that stay. See bjj-platform ADR-0028 and spec 009 (#9180, #9181).
#
# Searches tracked and untracked (not ignored) files, case-insensitively, for
# bjjeire / bjj-eire / bjj_eire / BjjEire / "BJJ Éire" / "BJJ Eire", in file contents
# and in file and folder names. scripts/check-platform-name.allow lists what may stay:
#   file  <ERE>   skip every line of a file whose path matches
#   token <ERE>   remove that text from a line before the line is checked
# A line fails if the old name is still in it after its allowed tokens are removed.
#
# Usage: scripts/check-platform-name.sh   (exit 0 clean, 1 old name found)
set -euo pipefail
export LC_ALL=C

cd "$(git rev-parse --show-toplevel)"

# Separators: hyphen, underscore, space, no-break space. "e": e, é, É, and the
# decomposed forms (e or E followed by U+0301). Byte-wise, because LC_ALL=C.
readonly PATTERN=$'bjj([-_ ]|\xc2\xa0)*(e|\xc3\xa9|\xc3\x89|[eE]\xcc\x81)ire'
readonly ALLOW="scripts/check-platform-name.allow"

rules() { # rules <kind>: the ERE alternation of one kind of rule
  sed -n -E "s/^$1[[:space:]]+//p" "$ALLOW" | paste -sd '|' -
}
file_re="$(rules file)"
token_re="$(rules token)"

fail_unless_no_match() { # fail_unless_no_match <status> <what>: grep exit 1 means "nothing found"
  if (($1 > 1)); then
    echo "check-platform-name: $2 failed with exit $1" >&2
    exit 2
  fi
}

# Collected in this shell, not a subshell, so a failed search stops the check
# instead of looking like a clean result.
status=0
content_hits="$(git grep -n -I -i -E --untracked "$PATTERN")" || status=$?
fail_unless_no_match "$status" "git grep"
files="$(git ls-files --cached --others --exclude-standard)"
status=0
name_hits="$(grep -i -E "$PATTERN" <<<"$files")" || status=$?
fail_unless_no_match "$status" "the file-name search"
if [[ -n "$name_hits" ]]; then
  name_hits="$(sed 's/$/:0:(file name)/' <<<"$name_hits")"
fi

failures=0
while IFS= read -r line; do
  path="${line%%:*}"
  if [[ -n "$file_re" ]] && grep -q -E "$file_re" <<<"$path"; then
    continue
  fi
  rest="$line"
  if [[ -n "$token_re" ]]; then
    rest="$(sed -E $'s\x01'"${token_re}"$'\x01\x01g' <<<"$line")"
  fi
  if grep -q -i -E "$PATTERN" <<<"$rest"; then
    printf '%s\n' "$line"
    failures=$((failures + 1))
  fi
done < <(printf '%s\n%s\n' "$content_hits" "$name_hits" | grep -v '^$' | sort -u)

if ((failures > 0)); then
  printf '\n%d line(s) still name the platform the old way. Rename them to bjj-platform / "BJJ Platform",\n' "$failures" >&2
  printf 'or, if the name belongs to the BJJ Éire organisation or an outside system, add a rule with its reason to %s.\n' "$ALLOW" >&2
  exit 1
fi
echo "No old platform name outside ${ALLOW}."
