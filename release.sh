#!/usr/bin/env bash
# release.sh -- create the next vX.Y.Z GitHub release (auto-generated notes)
# and, optionally, move the floating major tag (v1) to the same commit.
# Called by action.yaml; every input arrives as an env var.
#
#   BUMP            patch | minor | major          (default patch)
#   MOVE_MAJOR_TAG  true: point v<MAJOR> at the release commit, creating it
#                   if absent. A `major` bump therefore creates v2 and leaves
#                   v1 where it is -- v1 consumers never get a breaking change.
#   INITIAL_VERSION the "latest" when the repo has no release yet (default v0.0.0)
#   TARGET_SHA      commit to release (default: the workflow's GITHUB_SHA)
#   GH_TOKEN, REPO  contents: write on REPO
#
# GitHub can leave a release half made: on 2026-12-30 POST /releases answered
# 500 after creating the tag but no release. plan_release reads what exists
# before every POST, so this run, or the next one for the commit, finishes it.
#
# tests/test-release.sh sources this with RELEASE_SH_LIB=1 for the pure parts.
set -euo pipefail

SEMVER='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'

next_version() {  # next_version <vX.Y.Z> <patch|minor|major>
  [[ $1 =~ $SEMVER ]] || { echo "not a vX.Y.Z release tag: '$1'" >&2; return 1; }
  local ma=${BASH_REMATCH[1]} mi=${BASH_REMATCH[2]} pa=${BASH_REMATCH[3]}
  case $2 in
    patch) echo "v$ma.$mi.$((pa + 1))" ;;
    minor) echo "v$ma.$((mi + 1)).0" ;;
    major) echo "v$((ma + 1)).0.0" ;;
    *) echo "bump must be patch, minor or major, got '$2'" >&2; return 1 ;;
  esac
}

major_tag() {  # major_tag <vX.Y.Z> -> vX
  [[ $1 =~ $SEMVER ]] || { echo "not a vX.Y.Z release tag: '$1'" >&2; return 1; }
  echo "v${BASH_REMATCH[1]}"
}

release_payload() {  # release_payload <new tag> <sha> <previous release tag, or "">
  # The previous release is named explicitly. Left to itself, GitHub picks
  # the base for the notes; on a first release it picked a floating v1 tag
  # one commit back (kustomize-validate-action v1.0.1: 1 PR of 17 listed).
  jq -n --arg t "$1" --arg s "$2" --arg p "$3" \
    '{tag_name: $t, target_commitish: $s, name: $t, generate_release_notes: true}
     + (if $p == "" then {} else {previous_tag_name: $p} end)'
}

api() {  # api <METHOD> <path> [json] -> sets $STATUS and $BODY
  # Call it plainly, never as $(api ...): a command substitution is a
  # subshell, and the STATUS it set would vanish with it.
  local f; f=$(mktemp)
  # The time limit turns a hung request into "no answer" (STATUS 000).
  STATUS=$(curl -sS --connect-timeout 10 --max-time 60 -o "$f" -w '%{http_code}' -X "$1" \
    -H "Authorization: Bearer $GH_TOKEN" -H "Accept: application/vnd.github+json" \
    ${3:+-H "Content-Type: application/json" -d "$3"} \
    "https://api.github.com/repos/$REPO$2") || STATUS=000
  BODY=$(cat "$f"); rm -f "$f"
}

POST_TRIES=3
POST_WAIT=10   # seconds between a POST without a clear answer and the next read

tag_commit() {  # tag_commit <tag> -> sets $COMMIT, "" when there is no such tag
  local type sha
  COMMIT=""
  api GET "/git/ref/tags/$1"
  case $STATUS in
    404) return 0 ;;
    200) ;;
    *) echo "::error::reading tag $1: HTTP $STATUS $BODY"; return 1 ;;
  esac
  type=$(jq -r '.object.type // ""' <<<"$BODY") || type=""
  sha=$(jq -r '.object.sha // ""' <<<"$BODY") || sha=""
  if [ "$type" = tag ]; then   # annotated: the ref names the tag object, not the commit
    api GET "/git/tags/$sha"
    [ "$STATUS" = 200 ] || { echo "::error::reading annotated tag $1: HTTP $STATUS $BODY"; return 1; }
    type=$(jq -r '.object.type // ""' <<<"$BODY") || type=""
    sha=$(jq -r '.object.sha // ""' <<<"$BODY") || sha=""
  fi
  [ "$type" = commit ] && [ -n "$sha" ] || { echo "::error::tag $1 does not point at a commit; not releasing it"; return 1; }
  COMMIT=$sha
}

release_kind() {  # release_kind <tag> -> sets $KIND: none, draft, prerelease or published
  local found
  KIND=none
  api GET "/releases/tags/$1"
  case $STATUS in
    200) found=$BODY ;;
    404) # This endpoint never shows a draft; the list does (newest first).
         api GET "/releases?per_page=100"
         [ "$STATUS" = 200 ] || { echo "::error::reading the releases: HTTP $STATUS $BODY"; return 1; }
         found=$(jq -c --arg t "$1" 'if type == "array" then map(select(.tag_name == $t))[0] else {} end' <<<"$BODY") || found="{}"
         [ "$found" != null ] || return 0 ;;
    *) echo "::error::reading release $1: HTTP $STATUS $BODY"; return 1 ;;
  esac
  KIND=$(jq -r 'if .draft == true then "draft"
                elif .draft == false and .prerelease == true then "prerelease"
                elif .draft == false and .prerelease == false then "published"
                else "unknown" end' <<<"$found") || KIND=unknown
  [ "$KIND" != unknown ] || { echo "::error::reading release $1: unexpected answer from GitHub"; return 1; }
}

plan_release() {  # plan_release <new> <sha> <prev> -> sets $PLAN: create or exists; fails to refuse
  # Reads only. It never picks another version, and it never touches a tag or
  # a release that exists: what it cannot finish safely goes to a person.
  local new=$1 sha=$2 prev=$3 fix
  tag_commit "$new" || return 1
  release_kind "$new" || return 1

  # releases/latest skips drafts and prereleases, so both can be here. Either
  # may be deliberate: do not publish, deploy or duplicate it.
  case $KIND in
    draft)
      echo "::error::$new already has a draft release; not creating a second one. Publish it (gh release edit $new --repo $REPO --draft=false) or delete the draft, then re-run."
      return 1 ;;
    prerelease)
      echo "::error::$new already exists as a prerelease; not deploying it. If it is the real release: gh release edit $new --repo $REPO --prerelease=false --latest, then re-run."
      return 1 ;;
  esac

  if [ -z "$COMMIT" ]; then
    [ "$KIND" = none ] || { echo "::error::release $new exists but has no tag, so its commit is unknown; not releasing over it"; return 1; }
    PLAN=create
  elif [ "$COMMIT" = "$sha" ]; then
    if [ "$KIND" = none ]; then
      echo "tag $new is already at this commit but has no release (left half made): creating the release"
      PLAN=create
    else
      echo "release $new already exists for this commit: going on with it"
      PLAN=exists
    fi
  elif [ "$KIND" = none ]; then
    # Not skipped to the next version. A tag a person pushed looks the same as
    # one GitHub left behind, and the run that owns it may still be finishing:
    # its release would then become "latest" after a higher one.
    fix="gh release create $new --repo $REPO --verify-tag --generate-notes${prev:+ --notes-start-tag $prev}"
    echo "::error::tag $new is at another commit ($COMMIT) and has no release; not moving or skipping it"
    echo "::error::if an earlier run left it, finish that release, then re-run this one. Re-run the failed run for that commit, or: $fix"
    return 1
  else
    echo "::error::$new is released at another commit ($COMMIT), but releases/latest says '${prev:-none}'. If another run just made it, re-run; if not, mark the newest release as latest first."
    return 1
  fi
}

main() {
  local bump=${BUMP:-patch} sha=${TARGET_SHA:-${GITHUB_SHA:?}} latest new want prev="" try=0

  # Only a 404 means "no release yet". Anything else (401, 403, 5xx) used to
  # fall back to INITIAL_VERSION too, which would quietly cut v0.0.1 into a
  # repo already at v0.1.1.
  api GET /releases/latest
  case $STATUS in
    200) latest=$(jq -r .tag_name <<<"$BODY"); prev=$latest ;;
    404) latest=${INITIAL_VERSION:-v0.0.0}; echo "no release yet; starting from $latest"
         # No release to name as the base, so GitHub picks one -- possibly a
         # tag that is not a release (a floating v1), giving short notes.
         api GET "/tags?per_page=1"
         if [ "$STATUS" = 200 ] && [ "$(jq length <<<"$BODY")" -gt 0 ]; then
           echo "::warning::first release, but the repo already has tags: GitHub picks the notes' base itself and they may be short. Check them; edit the release body if needed."
         fi ;;
    *) echo "::error::reading the latest release: HTTP $STATUS $BODY"; return 1 ;;
  esac
  new=$(next_version "$latest" "$bump")

  echo "Releasing $new ($bump bump from $latest) at $sha"
  # A POST that answers 5xx, or not at all, may still have made the tag, the
  # release, or both. So never repeat it blindly: wait, read, and POST again
  # only if there is still no release. A 4xx is an answer: never repeated.
  while :; do
    plan_release "$new" "$sha" "$prev" || return 1
    [ "$PLAN" = create ] || break
    if [ "$try" -ge "$POST_TRIES" ]; then
      echo "::error::creating release $new failed $try times and it still does not exist. Re-run later: a re-run finishes what is there."
      return 1
    fi
    try=$((try + 1))
    api POST /releases "$(release_payload "$new" "$sha" "$prev")"
    case $STATUS in
      201) echo "release: $(jq -r .html_url <<<"$BODY")"; break ;;
      5??|000) echo "::warning::creating release $new: HTTP $STATUS $BODY (try $try of $POST_TRIES); reading what exists in ${POST_WAIT}s"
               sleep "$POST_WAIT" ;;
      *) echo "::error::creating release $new: HTTP $STATUS $BODY"; return 1 ;;
    esac
  done
  echo "tag=$new" >> "${GITHUB_OUTPUT:-/dev/null}"

  [ "${MOVE_MAJOR_TAG:-false}" = true ] || return 0
  local mt; mt=$(major_tag "$new")
  api GET "/git/ref/tags/$mt"
  case $STATUS in
    200) api PATCH "/git/refs/tags/$mt" "$(jq -n --arg s "$sha" '{sha: $s, force: true}')"; want=200 ;;
    404) api POST /git/refs "$(jq -n --arg r "refs/tags/$mt" --arg s "$sha" '{ref: $r, sha: $s}')"; want=201 ;;
    *) BODY="(lookup of $mt failed)"; want=x ;;
  esac
  if [ "$STATUS" != "$want" ]; then
    # The release exists; only the move failed. Re-running would cut ANOTHER
    # release, so say exactly how to finish this one by hand.
    echo "::error::$new released, but moving $mt failed: HTTP $STATUS $BODY"
    echo "::error::finish by hand: git tag -f $mt $sha && git push --force origin refs/tags/$mt"
    return 1
  fi
  echo "$mt -> $sha"
  echo "major-tag=$mt" >> "${GITHUB_OUTPUT:-/dev/null}"
}

[ -n "${RELEASE_SH_LIB:-}" ] || main "$@"
