#!/usr/bin/env bash
# Unit tests for release.sh: the pure parts (next version, floating major tag,
# what it refuses), then main() against a stub of api(). The stub proves the
# decisions, not GitHub's behavior: a mock encodes what we THINK the API does.
# The dogfood release in .github/workflows/release.yaml proves the real calls.
#
#   tests/test-release.sh
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
# shellcheck source=release.sh
RELEASE_SH_LIB=1 . ./release.sh
set +e   # release.sh turns errexit on; here a failing command is a result to report
fail=0

expect() {  # expect <want> <cmd...>: stdout of a command that must succeed
  local want=$1; shift
  local got; got=$("$@" 2>/dev/null) || { echo "FAIL: $* exited non-zero, want $want"; fail=1; return; }
  if [ "$got" = "$want" ]; then echo "ok: $* -> $got"; else echo "FAIL: $* -> $got, want $want"; fail=1; fi
}
refuse() {  # refuse <cmd...>: must fail
  if "$@" >/dev/null 2>&1; then echo "FAIL: $* succeeded, want refusal"; fail=1; else echo "ok: refused $*"; fi
}

expect v0.1.2 next_version v0.1.1 patch
expect v0.2.0 next_version v0.1.1 minor
expect v1.0.0 next_version v0.1.1 major
expect v0.0.1 next_version v0.0.0 patch   # initial-version default
expect v1.1.0 next_version v1.0.9 minor   # minor resets patch
expect v2.0.0 next_version v1.4.7 major   # major resets both
expect v1.0.10 next_version v1.0.9 patch  # numeric, not lexical

expect v1 major_tag v1.0.1
expect v0 major_tag v0.2.0
expect v12 major_tag v12.3.4

refuse next_version v0.1.1 ""             # empty bump
refuse next_version v0.1.1 Patch          # only the three exact words
refuse next_version v0.1.1 hotfix
refuse next_version v1 patch              # a floating tag is not a release version
refuse next_version 1.2.3 patch           # v prefix required (git-tag convention)
refuse next_version v1.2.3-rc1 patch      # no prereleases
refuse next_version v1.2 patch
refuse next_version v01.2.3 patch         # leading zero
refuse major_tag v1

# The notes must be generated against the PREVIOUS RELEASE, named explicitly.
# Left to itself GitHub picks a base -- on kustomize-validate-action's first
# release it picked the floating v1 tag, and v1.0.1's notes listed 1 PR of 17.
p=$(release_payload v1.2.4 abc123 v1.2.3)
expect v1.2.3 jq -r .previous_tag_name <<<"$p"
expect true jq -r .generate_release_notes <<<"$p"
expect abc123 jq -r .target_commitish <<<"$p"
expect v1.2.4 jq -r .tag_name <<<"$p"
# First release: no previous release exists, so none may be named.
expect false jq 'has("previous_tag_name")' <<<"$(release_payload v0.0.1 abc123 "")"

# api() sets $STATUS in the calling shell. Called as $(api ...), it runs in a
# subshell and STATUS is lost: main() died "STATUS: unbound variable" on every
# path when this was first written (caught by a real-API probe, not by these
# unit tests, which is why this static check exists).
if grep -nE '^[^#]*\$\(api ' release.sh; then
  echo "FAIL: api called inside \$( ) above -- STATUS would be lost"; fail=1
else
  echo "ok: api is never called in a subshell"
fi

# --- main(), composed. api() is the only I/O, so it is replaced by a stub
# that serves scripted responses and records every call. The answers have the
# shape the REAL API returned: the 2026-10-28 probe (200 latest, 404 no
# release / unknown tag, 401 bad token, 200 existing v1 ref) and the
# 2026-12-30 one (releases/tags/X is 404 for a tag without a release; a ref
# carries object.type and object.sha; an annotated tag's ref has type "tag").
#
# One response is 'STATUS|BODY'. Several, one per line, are served in turn to
# successive calls of the same endpoint; the last one repeats.
declare -A RESP
api() {
  local key="$1 $2" n answers
  echo "$key $( [ -n "${3:-}" ] && jq -c . <<<"$3")" >> "$CALLS"   # one line per call
  if [ -z "${RESP[$key]:-}" ]; then
    # Not a 5xx: release.sh handles those, which would hide a test's mistake.
    echo "UNSCRIPTED $key" >> "$CALLS"; STATUS=418; BODY="unscripted: $key"; return
  fi
  n=$(grep -cF -- "$key " "$CALLS")
  mapfile -t answers <<<"${RESP[$key]}"
  [ "$n" -le "${#answers[@]}" ] || n=${#answers[@]}
  STATUS=${answers[n-1]%%|*}; BODY=${answers[n-1]#*|}
}
# shellcheck disable=SC2329  # release.sh calls it
sleep() { echo "SLEEP $1" >> "$CALLS"; }   # recorded, never waited for
run_main() {  # run_main <MOVE_MAJOR_TAG> -> exit code; calls in $CALLS, log in $LOG
  CALLS=$(mktemp -p "$TMP"); GITHUB_OUTPUT=$(mktemp -p "$TMP"); LOG=$(mktemp -p "$TMP")
  ( GH_TOKEN=x REPO=o/r GITHUB_SHA=sha1 MOVE_MAJOR_TAG=$1 BUMP=patch INITIAL_VERSION=v1.0.0 main ) >"$LOG" 2>&1
}
posted() { grep '^POST /releases ' "$CALLS" | sed 's#^POST /releases ##'; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

RESP=(["GET /releases/latest"]='200|{"tag_name":"v1.2.3"}' ["GET /git/ref/tags/v1.2.4"]='404|{}'
      ["POST /releases"]='201|{"html_url":"u"}' ["GET /git/ref/tags/v1"]='200|{}' ["PATCH /git/refs/tags/v1"]='200|{}'
      ["GET /releases/tags/v1.2.4"]='404|{}' ["GET /releases?per_page=100"]='200|[]')
if run_main true; then
  expect v1.2.3 jq -r .previous_tag_name <<<"$(posted)"
  expect sha1 jq -r .target_commitish <<<"$(posted)"
  expect sha1 jq -r .sha <<<"$(grep '^PATCH /git/refs/tags/v1 ' "$CALLS" | sed 's#^PATCH /git/refs/tags/v1 ##')"
  expect "tag=v1.2.4" grep -x tag=v1.2.4 "$GITHUB_OUTPUT"
else echo "FAIL: main failed on the happy path: $(cat "$CALLS")"; fail=1; fi

RESP=(["GET /releases/latest"]='404|{}' ["GET /tags?per_page=1"]='200|[{"name":"v1"}]'
      ["GET /git/ref/tags/v1.0.1"]='404|{}' ["POST /releases"]='201|{"html_url":"u"}'
      ["GET /releases/tags/v1.0.1"]='404|{}' ["GET /releases?per_page=100"]='200|[]')
if run_main false; then
  expect false jq 'has("previous_tag_name")' <<<"$(posted)"
  expect v1.0.1 jq -r .tag_name <<<"$(posted)"
else echo "FAIL: main failed on a first release: $(cat "$CALLS")"; fail=1; fi

# Everything a fallback would need is scripted, so only main() rejecting the
# 401 itself can stop a release (the old code fell back to initial-version).
RESP=(["GET /releases/latest"]='401|{"message":"Bad credentials"}' ["GET /tags?per_page=1"]='200|[]'
      ["GET /git/ref/tags/v1.0.1"]='404|{}' ["POST /releases"]='201|{"html_url":"u"}'
      ["GET /releases/tags/v1.0.1"]='404|{}' ["GET /releases?per_page=100"]='200|[]')
if run_main false; then echo "FAIL: main succeeded on a 401"; fail=1
elif [ -n "$(posted)" ]; then echo "FAIL: a 401 still created a release"; fail=1
else echo "ok: a 401 on the latest-release read fails without releasing"; fi

# --- A release that GitHub left half made. On 2026-12-30 POST /releases
# answered 500 after creating the tag but no release. releases/latest then
# still named the version before it, so every later run chose the same version
# again and refused it: "tag already exists".
NONE='404|{"message":"Not Found"}'
TAG_HERE='200|{"object":{"type":"commit","sha":"sha1"}}'
TAG_ELSEWHERE='200|{"object":{"type":"commit","sha":"sha0"}}'
TAG_ANNOTATED='200|{"object":{"type":"tag","sha":"tagobj"}}'
PUBLISHED='200|{"tag_name":"v1.2.4","draft":false,"prerelease":false,"html_url":"u"}'
PRERELEASE='200|{"tag_name":"v1.2.4","draft":false,"prerelease":true,"html_url":"u"}'
DRAFT_LIST='200|[{"tag_name":"v1.2.4","draft":true,"prerelease":false,"html_url":"u"}]'
OTHER_LIST='200|[{"tag_name":"v1.2.5","draft":true,"prerelease":false},{"tag_name":"v1.2.3","draft":false,"prerelease":false}]'
CREATED='201|{"html_url":"u"}'
ERR500='500|{"message":"Server Error"}'
NOANSWER='000|'

script() {  # script <tag answers> <release-by-tag answers> <POST answers> [release list answers]
  RESP=(["GET /releases/latest"]='200|{"tag_name":"v1.2.3"}'
        ["GET /git/ref/tags/v1.2.4"]=$1 ["GET /releases/tags/v1.2.4"]=$2
        ["POST /releases"]=$3 ["GET /releases?per_page=100"]=${4:-$OTHER_LIST}
        ["GET /git/ref/tags/v1"]='200|{}' ["PATCH /git/refs/tags/v1"]='200|{}')
}
then_() { local IFS=$'\n'; echo "$*"; }   # several answers, served in turn
bad() { echo "FAIL: $1"; sed 's/^/    call: /' "$CALLS"; sed 's/^/    log:  /' "$LOG"; fail=1; }
check() {  # check <released|refused> <number of POSTs> <text the log must have> <what it proves>
  local got=refused posts writes
  run_main true && got=released
  posts=$(grep -c '^POST /releases ' "$CALLS")
  # Whatever happened, the only tag that may be written is the floating v1.
  writes=$(grep -E '^(POST|PATCH|PUT|DELETE) ' "$CALLS" | grep -vE '^(POST /releases|PATCH /git/refs/tags/v1) ')
  if grep -q '^UNSCRIPTED' "$CALLS"; then bad "$4: a call the test did not script"
  elif [ "$got" != "$1" ]; then bad "$4: $got, want $1"
  elif [ "$posts" != "$2" ]; then bad "$4: $posts POST /releases, want $2"
  elif [ -n "$writes" ]; then bad "$4: wrote $writes"
  elif ! grep -qF -- "$3" "$LOG"; then bad "$4: the log does not say '$3'"
  elif [ "$1" = released ] && ! { grep -qx tag=v1.2.4 "$GITHUB_OUTPUT" && grep -qx major-tag=v1 "$GITHUB_OUTPUT"; }; then
    bad "$4: released, but tag= or major-tag= is not in the output"
  elif [ "$1" = refused ] && { [ -s "$GITHUB_OUTPUT" ] || grep -q '^PATCH' "$CALLS"; }; then
    bad "$4: refused, but wrote an output or moved v1"
  else echo "ok: $4"; fi
}

script "$(then_ "$NONE" "$TAG_HERE")" "$NONE" "$(then_ "$ERR500" "$CREATED")"
check released 2 "has no release" "the incident: POST answers 500 with the tag made; the same run finishes it"
# The wait must be between the failed POST and the next read, or the read
# can miss what GitHub is still writing.
expect "POST /releases,SLEEP 10,GET /git/ref/tags/v1.2.4" paste -sd, \
  <(sed -nE '/^POST \/releases /{s/^(POST [^ ]+) .*/\1/;N;N;s/ $//;p;q}' "$CALLS")

script "$TAG_HERE" "$NONE" "$CREATED"
check released 1 "has no release" "a re-run after the incident creates the missing release"
expect v1.2.4,sha1,v1.2.3 jq -r '[.tag_name, .target_commitish, .previous_tag_name] | join(",")' <<<"$(posted)"

script "$TAG_HERE" "$PUBLISHED" "$CREATED"
check released 0 "already exists for this commit" "a published release of this commit (releases/latest lags): goes on, creates none"

script "$(then_ "$NONE" "$TAG_HERE")" "$(then_ "$NONE" "$PUBLISHED")" "$ERR500"
check released 1 "already exists for this commit" "POST answers 500 but made the release: goes on, no second POST"
script "$(then_ "$NONE" "$TAG_HERE")" "$(then_ "$NONE" "$PUBLISHED")" "$NOANSWER"
check released 1 "already exists for this commit" "POST gives no answer but made the release: goes on, no second POST"
script "$NONE" "$NONE" "$(then_ "$NOANSWER" "$CREATED")"
check released 2 "HTTP 000" "POST gives no answer and made nothing: tried again after a new read"
# The list can show a release that the by-tag read does not find yet.
script "$TAG_HERE" "$NONE" "$CREATED" '200|[{"tag_name":"v1.2.4","draft":false,"prerelease":false,"html_url":"u"}]'
check released 0 "already exists for this commit" "a published release seen only in the list counts"

script "$NONE" "$NONE" "$ERR500"
check refused 3 "3 times" "POST answers 500 every time: stops after 3"
expect 3 grep -c '^SLEEP' "$CALLS"
script "$(then_ "$NONE" "$NONE" "$NONE" "$TAG_HERE")" "$(then_ "$NONE" "$NONE" "$NONE" "$PUBLISHED")" "$ERR500"
check released 3 "already exists for this commit" "the last POST answers 500 but made the release: a last read finds it"
for s in 400 401 403 404 422 429; do
  script "$NONE" "$NONE" "$(then_ "$s|{\"message\":\"no\"}" "$CREATED")"
  check refused 1 "HTTP $s" "POST answers $s: never retried"
done

# A draft or a prerelease does not show in releases/latest. A person can have
# made either on purpose, so neither is published or deployed from here.
script "$TAG_HERE" "$NONE" "$CREATED" "$DRAFT_LIST"
check refused 0 "gh release edit v1.2.4 --repo o/r --draft=false" "a draft for the version is refused, not duplicated"
script "$NONE" "$NONE" "$CREATED" "$DRAFT_LIST"
check refused 0 "draft" "a draft whose tag does not exist yet is refused too"
script "$NONE" "$NONE" "$ERR500" "$(then_ "$OTHER_LIST" "$DRAFT_LIST")"
check refused 1 "draft" "POST answers 500 and left a draft: refused, no second POST"
script "$TAG_HERE" "$PRERELEASE" "$CREATED"
check refused 0 "gh release edit v1.2.4 --repo o/r --prerelease=false" "a prerelease of this commit is refused"

# This replaces "an existing tag is refused without releasing". That rule was
# too wide: it also refused the tag of our own unfinished release. What it
# protected still holds for a tag on ANOTHER commit.
script "$TAG_ELSEWHERE" "$NONE" "$CREATED"
check refused 0 "gh release create v1.2.4 --repo o/r --verify-tag --generate-notes --notes-start-tag v1.2.3" \
  "a tag on another commit without a release is refused, with the repair command"
script "$TAG_ELSEWHERE" "$PUBLISHED" "$CREATED"
check refused 0 "is released at another commit" "a version released from another commit is refused"
script "$TAG_ELSEWHERE" "$NONE" "$CREATED" "$DRAFT_LIST"
check refused 0 "draft" "a draft on another commit's tag: no advice to create a second release"
script "$(then_ "$NONE" "$TAG_ELSEWHERE")" "$NONE" "$ERR500"
check refused 1 "another commit" "another run took the version while POST failed: refused"
script "$NONE" "$PUBLISHED" "$CREATED"
check refused 0 "has no tag" "a release whose tag is gone is refused"

# An annotated tag's ref names the tag object; the commit is one read further.
script "$TAG_ANNOTATED" "$NONE" "$CREATED"
RESP["GET /git/tags/tagobj"]=$TAG_HERE
check released 1 "has no release" "an annotated tag on this commit is followed to its commit"
RESP["GET /git/tags/tagobj"]=$TAG_ELSEWHERE
check refused 0 "another commit" "an annotated tag on another commit is refused"
RESP["GET /git/tags/tagobj"]='200|{"object":{"type":"tag","sha":"sha1"}}'
check refused 0 "does not point at a commit" "a tag of a tag is refused, not guessed at"
RESP["GET /git/tags/tagobj"]='502|bad gateway'
check refused 0 "HTTP 502" "a failed read of the tag object stops the run"

# A failed read is not "no tag" or "no release", before a POST or after one.
for s in 000 401 403 500 503; do
  script "$s|x" "$NONE" "$CREATED"
  check refused 0 "HTTP $s" "reading the tag answers $s: stops"
  script "$TAG_HERE" "$s|x" "$CREATED"
  check refused 0 "HTTP $s" "reading the release answers $s: stops"
  script "$TAG_HERE" "$NONE" "$CREATED" "$s|x"
  check refused 0 "HTTP $s" "reading the release list answers $s: stops"
  script "$(then_ "$NONE" "$s|x")" "$NONE" "$(then_ "$ERR500" "$CREATED")"
  check refused 1 "HTTP $s" "reading the tag after a failed POST answers $s: stops, no second POST"
done
# Nor is a 200 without the expected fields.
script '200|{}' "$NONE" "$CREATED"
check refused 0 "does not point at a commit" "a tag answer without an object is refused"
script "$TAG_HERE" '200|{}' "$CREATED"
check refused 0 "unexpected answer" "a release answer without draft/prerelease is refused"
script "$TAG_HERE" "$NONE" "$CREATED" '200|{}'
check refused 0 "unexpected answer" "a release list that is not a list is refused"

# --- Every start state against every way POST can go wrong, on a small fake
# of GitHub that keeps state: T is the version's commit (or empty), RELS the
# releases that carry the version. The rule under all the cases above: no run
# makes a second release, moves the version tag, or succeeds without exactly
# one published release of this commit.
api() {
  STATUS=404; BODY='{}'
  case "$1 $2" in
    "GET /releases/latest") STATUS=200; BODY='{"tag_name":"v1.2.3"}' ;;
    "GET /git/ref/tags/v1.2.4") [ -z "$T" ] || { STATUS=200; BODY="{\"object\":{\"type\":\"commit\",\"sha\":\"$T\"}}"; } ;;
    "GET /releases/tags/v1.2.4") case $RELS in *P*) STATUS=200 BODY=${PUBLISHED#*|} ;; *R*) STATUS=200 BODY=${PRERELEASE#*|} ;; esac ;;
    "GET /releases?per_page=100") STATUS=200; BODY='[]'; case $RELS in *D*) BODY=${DRAFT_LIST#*|} ;; esac ;;
    "POST /releases")
      local how=${HOW%% *}; [[ $HOW != *" "* ]] || HOW=${HOW#* }   # the last way repeats
      STATUS=500
      case $how in
        ok)    T=${T:-sha1}; RELS+=P; STATUS=201; BODY='{"html_url":"u"}' ;;
        tag)   T=${T:-sha1} ;;
        all)   T=${T:-sha1}; RELS+=P ;;
        draft) RELS+=D ;;
        nothing) ;;
      esac ;;
    *) echo "write or read out of bounds: $1 $2" >> "$WORLD" ;;
  esac
}
runs=0 wrong=0
sweep() {  # sweep <tag commit> <releases> <how POST goes, in turn>
  WORLD=$(mktemp -p "$TMP"); CALLS=/dev/null
  ( T=$1 RELS=$2 HOW=$3
    GH_TOKEN=x REPO=o/r GITHUB_SHA=sha1 BUMP=patch GITHUB_OUTPUT=/dev/null main >/dev/null 2>&1 && ok=yes || ok=no
    # A tag is never moved: set at the start, it is the same at the end.
    [ -z "$1" ] || [ "$T" = "$1" ] || echo "tag moved to $T"
    [ ${#RELS} -le 1 ] || echo "releases: $RELS"
    [ "$ok" = no ] || [ "$T/$RELS" = sha1/P ] || echo "succeeded with $T/$RELS" ) >> "$WORLD"
  runs=$((runs + 1))
  [ ! -s "$WORLD" ] || { echo "FAIL: from tag='$1' releases='$2' POST='$3': $(cat "$WORLD")"; wrong=$((wrong + 1)); fail=1; }
}
for t in "" sha1 sha0; do for r in "" D R P; do
  for a in ok nothing tag all draft; do for b in ok nothing tag all draft; do
    # Only a start without a release can reach POST; one run covers the others.
    [ -z "$r" ] || [ "$a$b" = okok ] || continue
    sweep "$t" "$r" "$a $b"
  done; done
done; done
if [ $wrong = 0 ] && [ $runs = 84 ]; then echo "ok: $runs start states and POST failures: never a second release or a moved tag"
else echo "FAIL: sweep: $wrong wrong of $runs runs (want 84 runs)"; fail=1; fi

[ $fail -eq 0 ] && echo "TEST-RELEASE-COMPLETE"
exit $fail
