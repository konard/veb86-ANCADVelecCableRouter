#!/usr/bin/env bash
# Tests scripts/publish-release.sh against a fake `gh` that keeps the GitHub state (tags, releases, assets) in files
# and injects failures, including the `HTTP 500 (https://api.github.com/repos/.../releases)` of issue #3.
# Usage: scripts/test-publish-release.sh   (bash, coreutils; no network, no GitHub token)
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export GH_REPO=owner/repo RELEASE_RETRY_DELAY=0 RELEASE_ATTEMPTS=4
TAG=v1.2.3 SHA=1111111111111111111111111111111111111111 OTHER=2222222222222222222222222222222222222222
failures=0

mkdir -p "$WORK/bin" "$WORK/dist"
for f in A-v1.2.3.zip B-v1.2.3.zip manual-install-v1.2.3.zip release-manifest.txt; do echo "$f" > "$WORK/dist/$f"; done
echo "## notes" > "$WORK/notes.md"
ASSETS=("$WORK"/dist/*)

# Fake gh. State: $S/tags ("tag sha"), $S/releases ("id draft tag target name"), $S/assets/<release>/<name> (state),
# $S/faults ("op fail|fail-after|forbidden", each used once), $S/calls (every call).
cat > "$WORK/bin/gh" <<'MOCK'
#!/usr/bin/env bash
S=$MOCK_STATE
echo "$*" >> "$S/calls"
fault() { # op: prints the fault for op and consumes it
  local line; line=$(grep -m1 "^$1 " "$S/faults" 2>/dev/null) || return 1
  awk -v l="$line" '$0 == l && !done { done = 1; next } { print }' "$S/faults" > "$S/faults.tmp"; mv "$S/faults.tmp" "$S/faults"
  echo "${line#* }"
}
run() { # op, then the command that applies the change
  local op=$1 f; shift
  f=$(fault "$op") || { "$@"; return; }
  case $f in
    fail) echo "HTTP 500 (https://api.github.com/repos/$GH_REPO/$op)" >&2; exit 1 ;;
    fail-after) "$@" > /dev/null; echo "HTTP 500 (https://api.github.com/repos/$GH_REPO/$op)" >&2; exit 1 ;;
    forbidden) echo "HTTP 403: Resource not accessible by integration" >&2; exit 1 ;;
  esac
}
arg() { local k=$1; shift; for a; do case $a in "$k="*) echo "${a#*=}"; return ;; esac; done; }
touch "$S/tags" "$S/releases"; mkdir -p "$S/assets"
args="$*"
case $args in
  "release create"*) run create true; exit 0 ;; # the single call used before the fix
  "api repos/$GH_REPO/releases?per_page=100"*)
    run list awk -v t="$MOCK_TAG" '$3 == t { print $1, $2 }' "$S/releases" ;;
  "api repos/$GH_REPO/git/ref/tags/"*)
    tag=${2#repos/$GH_REPO/git/ref/tags/}
    sha=$(awk -v t="$tag" '$1 == t { print $2 }' "$S/tags")
    [ -n "$sha" ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
    run tagget echo "commit $sha" ;;
  "api -X POST repos/$GH_REPO/git/refs"*)
    tag=$(arg ref "$@"); tag=${tag#refs/tags/}
    add_tag() { echo "$tag $(arg sha "$@")" >> "$S/tags"; }
    run tagcreate add_tag "$@" ;;
  "api -X POST repos/$GH_REPO/releases "*)
    add_release() {
      id=$((100 + $(wc -l < "$S/releases")))
      target=$(arg target_commitish "$@"); echo "$id true $(arg tag_name "$@") ${target:-main} $(arg name "$@")" >> "$S/releases"
      mkdir -p "$S/assets/$id"; echo "$id"
    }
    run create add_release "$@" ;;
  "api repos/$GH_REPO/releases/"*"/assets?per_page=100"*)
    id=${2#repos/$GH_REPO/releases/}; id=${id%%/*}
    if [[ $args == *uploaded* ]]; then
      run assets grep -lx uploaded -r "$S/assets/$id" | xargs -r -n1 basename
    else
      name=$(sed -n 's/.*\.name == "\([^"]*\)".*/\1/p' <<< "$args")
      [ ! -f "$S/assets/$id/$name" ] || echo "$id/$name"
    fi ;;
  "api -X DELETE repos/$GH_REPO/releases/assets/"*) rm -f "$S/assets/${4#repos/$GH_REPO/releases/assets/}" ;;
  "api -X POST https://uploads.github.com/"*)
    id=${4#https://uploads.github.com/repos/$GH_REPO/releases/}; id=${id%%/*}; name=${4##*name=}
    [ ! -f "$S/assets/$id/$name" ] || { echo "HTTP 422: Validation Failed (already_exists)" >&2; exit 1; }
    upload() { echo uploaded > "$S/assets/$id/$name"; }
    run upload upload ;;
  "api -X PATCH repos/$GH_REPO/releases/"*)
    id=${4#repos/$GH_REPO/releases/}
    publish() {
      read -r _ _ tag target _ < <(awk -v i="$id" '$1 == i' "$S/releases")
      grep -q "^$tag " "$S/tags" || echo "$tag $target" >> "$S/tags"
      awk -v i="$id" -v n="$(arg name "$@")" '$1 == i { $2 = "false"; $5 = n } { print }' "$S/releases" > "$S/r.tmp"
      mv "$S/r.tmp" "$S/releases"
    }
    run publish publish "$@" ;;
  "api -X DELETE repos/$GH_REPO/releases/"*)
    id=${4#repos/$GH_REPO/releases/}; awk -v i="$id" '$1 != i' "$S/releases" > "$S/r.tmp"; mv "$S/r.tmp" "$S/releases" ;;
  *) echo "fake gh: unexpected call: $args" >&2; exit 64 ;;
esac
MOCK
chmod +x "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH" MOCK_TAG=$TAG

# new_case name [faults...]: fresh GitHub state for one scenario.
new_case() {
  CASE=$1; shift
  export MOCK_STATE="$WORK/state-$CASE"
  mkdir -p "$MOCK_STATE/assets"; touch "$MOCK_STATE/tags" "$MOCK_STATE/releases" "$MOCK_STATE/calls"
  printf '%s\n' "$@" | sed '/^$/d' > "$MOCK_STATE/faults"
}
publish() { "$ROOT/scripts/publish-release.sh" "$TAG" "$SHA" "Title $TAG" "$WORK/notes.md" "${ASSETS[@]}" > "$MOCK_STATE/out" 2>&1; }
check() { # description, command...
  if "${@:2}"; then echo "  ok: $1"; else echo "  FAIL: $1"; failures=$((failures + 1)); fi
}
count() { grep -c "$2" "$MOCK_STATE/$1" || true; }
published_ok() { # exactly one published release for $TAG with all four assets and the tag at $SHA
  [ "$(awk -v t="$TAG" '$3 == t' "$MOCK_STATE/releases" | wc -l)" -eq 1 ] &&
    awk -v t="$TAG" '$3 == t && $2 == "false"' "$MOCK_STATE/releases" | grep -q . &&
    [ "$(grep -rlx uploaded "$MOCK_STATE/assets" | wc -l)" -eq 4 ] &&
    grep -qx "$TAG $SHA" "$MOCK_STATE/tags"
}
expect_success() { if publish; then check "$1" published_ok; else echo "  FAIL: $1 (exit code $?)"; cat "$MOCK_STATE/out"; failures=$((failures + 1)); fi; }
expect_failure() { # description, expected text
  if publish; then echo "  FAIL: $1 (succeeded)"; failures=$((failures + 1))
  else check "$1" grep -q "$2" "$MOCK_STATE/out"; fi
}

echo "Before the fix: one gh release create call loses the release on HTTP 500"
new_case old "create fail"
if gh release create "$TAG" "${ASSETS[@]}" --target "$SHA" 2> "$MOCK_STATE/out"; then
  echo "  FAIL: the fake gh did not fail"; failures=$((failures + 1))
else
  check "fails with HTTP 500 and publishes nothing" grep -q "HTTP 500" "$MOCK_STATE/out"
fi

echo "Fresh release"
new_case fresh
expect_success "tag created, draft created, assets uploaded, published"
check "tag created before the release" [ "$(grep -n 'git/refs' "$MOCK_STATE/calls" | cut -d: -f1)" -lt "$(grep -n 'POST repos/owner/repo/releases ' "$MOCK_STATE/calls" | cut -d: -f1)" ]
check "release created for the existing tag (no target_commitish)" [ "$(count calls target_commitish)" -eq 0 ]

echo "Issue #3: HTTP 500 when creating the release"
new_case create500 "create fail"
expect_success "retried and published"

echo "HTTP 500 returned after the release was created"
new_case create500after "create fail-after"
expect_success "published without a duplicate release"

echo "HTTP 500 on listing, tag lookup, tag creation, upload and publishing"
new_case many500 "list fail" "tagget fail" "tagcreate fail-after" "upload fail" "publish fail-after"
RELEASE_ATTEMPTS=6 expect_success "every step retried, published once"

echo "Draft with an incomplete asset and no tag left by an earlier failed run"
new_case draft
echo "100 true $TAG main old-title" > "$MOCK_STATE/releases"
mkdir -p "$MOCK_STATE/assets/100"; echo starter > "$MOCK_STATE/assets/100/A-v1.2.3.zip"
expect_success "draft resumed, broken asset replaced, tag created, published"
check "title updated on publishing" grep -q "^100 false $TAG main Title" "$MOCK_STATE/releases"

echo "Duplicate drafts"
new_case duplicates
printf '%s\n' "100 true $TAG main d1" "101 true $TAG main d2" > "$MOCK_STATE/releases"
mkdir -p "$MOCK_STATE/assets/100" "$MOCK_STATE/assets/101"
expect_success "one release published, the other draft deleted"

echo "Release already published"
new_case published
echo "100 false $TAG $SHA t" > "$MOCK_STATE/releases"; echo "$TAG $SHA" > "$MOCK_STATE/tags"
mkdir -p "$MOCK_STATE/assets/100"; for a in "${ASSETS[@]}"; do echo uploaded > "$MOCK_STATE/assets/100/$(basename "$a")"; done
expect_success "nothing changed"
check "no write requests" [ "$(grep -cE -- '-X (POST|PATCH|DELETE)' "$MOCK_STATE/calls")" -eq 0 ]
check "explains how to publish a new version" grep -q "already published" "$MOCK_STATE/out"

echo "The release API creates the tag when the token may not create refs"
new_case forbiddenTag "tagcreate forbidden"
expect_success "published"
check "target_commitish passed" [ "$(count calls "target_commitish=$SHA")" -eq 1 ]

echo "Tag points to another commit"
new_case wrongTag
echo "$TAG $OTHER" > "$MOCK_STATE/tags"
expect_failure "rejected with an explicit message" "already points to $OTHER"

echo "Persistent HTTP 500"
new_case persistent "create fail" "create fail" "create fail" "create fail"
expect_failure "gives up after RELEASE_ATTEMPTS attempts" "attempt 4 of 4"

echo "Non-transient error"
new_case forbidden "create forbidden"
expect_failure "fails at once" "attempt 1 of 4"

echo "Missing asset file"
new_case missingAsset
if "$ROOT/scripts/publish-release.sh" "$TAG" "$SHA" t "$WORK/notes.md" "$WORK/dist/none.zip" > "$MOCK_STATE/out" 2>&1; then
  echo "  FAIL: missing asset accepted"; failures=$((failures + 1))
else
  check "rejected before any request" [ ! -s "$MOCK_STATE/calls" ]
fi

if [ "$failures" -ne 0 ]; then echo "$failures check(s) failed"; exit 1; fi
echo "All publish-release checks passed"
