#!/usr/bin/env bash
# Publishes (or finishes publishing) the GitHub release <tag> with the given assets. Idempotent and re-runnable.
#
# Usage: scripts/publish-release.sh <tag> <target-sha> <title> <notes-file> <asset>...
# Environment: GH_REPO (owner/repo), GH_TOKEN (contents: write),
#              RELEASE_ATTEMPTS (default 5), RELEASE_RETRY_DELAY (seconds, default 15; delay grows linearly).
#
# Why not a single `gh release create TAG ASSETS --target SHA` (issue #3): on 2026-11-25 that call failed in
# veb86/ANCADVelecCableRouter with `HTTP 500 (https://api.github.com/repos/.../releases)` and nothing was published,
# while the very same workflow on the very same commit succeeded in a fork. A server-side 5xx is not a reason to
# lose the release, so this script
#   1. creates the tag itself (git refs API) and then the release for the existing tag (--verify-tag), so GitHub does
#      not have to create a tag pointing at a commit that changes .github/workflows while creating the release;
#   2. creates the release as a draft, uploads the assets and only then publishes it, so a half-done release is never
#      visible to users;
#   3. re-reads the state before every attempt and retries on transient errors (HTTP 5xx/429, network errors), so a
#      request that failed with 500 after being applied does not create a duplicate;
#   4. resumes a draft left by an earlier failed run and adds missing assets to an already published release.
set -euo pipefail

if [ "$#" -lt 5 ]; then
  echo "Usage: $0 <tag> <target-sha> <title> <notes-file> <asset>..." >&2
  exit 2
fi
TAG=$1 SHA=$2 TITLE=$3 NOTES=$4
shift 4
ASSETS=("$@")
: "${GH_REPO:?GH_REPO (owner/repo) must be set}"
ATTEMPTS=${RELEASE_ATTEMPTS:-5}
DELAY=${RELEASE_RETRY_DELAY:-15}
TRANSIENT='HTTP 5[0-9][0-9]|HTTP 429|timed out|timeout|connection reset|connection refused|unexpected EOF|TLS handshake|i/o timeout|secondary rate limit'
readonly EXIT_TRANSIENT=75 EXIT_NOT_FOUND=44

for asset in "${ASSETS[@]}"; do
  [ -f "$asset" ] || { echo "::error::Release asset $asset does not exist." >&2; exit 1; }
done
[ -f "$NOTES" ] || { echo "::error::Release notes file $NOTES does not exist." >&2; exit 1; }

log() { echo "[publish-release] $*" >&2; }

# Runs gh; returns 75 for transient failures, 44 for HTTP 404 and gh's own exit code otherwise.
gh_call() {
  local err rc=0
  err=$(mktemp)
  gh "$@" 2> "$err" || rc=$?
  if [ "$rc" -ne 0 ]; then
    if grep -qiE "$TRANSIENT" "$err"; then rc=$EXIT_TRANSIENT
    elif grep -qE 'HTTP 404' "$err"; then rc=$EXIT_NOT_FOUND
    fi
    # A 404 is the expected answer of existence checks (QUIET_404=1), so it is not printed there.
    [ "$rc" -eq "$EXIT_NOT_FOUND" ] && [ "${QUIET_404:-0}" = 1 ] || sed 's/^/  gh: /' "$err" >&2
  fi
  rm -f "$err"
  return "$rc"
}

# Prints "<id> <draft>" of every release with tag $TAG (drafts included), the published one first.
list_releases() {
  local out
  out=$(gh_call api "repos/$GH_REPO/releases?per_page=100" --paginate \
    --jq ".[] | select(.tag_name == \"$TAG\") | \"\(.id) \(.draft)\"") || return $?
  printf '%s\n' "$out" | sed '/^$/d' | sort -k2,2 -s
}

# Prints "<id> <draft>" of the release with tag $TAG, nothing if there is none.
find_release() {
  local out
  out=$(list_releases) || return $?
  printf '%s\n' "$out" | sed '/^$/d' | head -n 1
}

# Prints the commit the tag points to, nothing if the tag does not exist.
tag_target() {
  local rc=0 out
  out=$(QUIET_404=1 gh_call api "repos/$GH_REPO/git/ref/tags/$TAG" --jq '.object.type + " " + .object.sha') || rc=$?
  [ "$rc" -eq "$EXIT_NOT_FOUND" ] && return 0
  [ "$rc" -eq 0 ] || return "$rc"
  if [ "${out%% *}" = tag ]; then # annotated tag: resolve the tag object to its commit
    gh_call api "repos/$GH_REPO/git/tags/${out#* }" --jq '.object.sha' || return $?
  else
    echo "${out#* }"
  fi
}

# Makes sure refs/tags/$TAG points to $SHA. Prints "verify" when the release can be created for the existing tag and
# "target" when the tag could not be created (the release API will then create it from --target).
ensure_tag() {
  local current rc=0
  current=$(tag_target) || return $?
  if [ -z "$current" ]; then
    log "Creating tag $TAG -> $SHA"
    gh_call api -X POST "repos/$GH_REPO/git/refs" -f "ref=refs/tags/$TAG" -f "sha=$SHA" > /dev/null || rc=$?
    [ "$rc" -eq "$EXIT_TRANSIENT" ] && return "$rc"
    current=$(tag_target) || return $?
    if [ -z "$current" ]; then
      log "Could not create the tag (exit code $rc); the release API will create it from the target commit."
      echo target
      return 0
    fi
  fi
  if [ "$current" != "$SHA" ]; then
    echo "::error::Tag $TAG already points to $current, not to $SHA. Bump <Version> in Directory.Build.props and AppVersion in installer_acad/PackageContents.xml, or delete the stale tag." >&2
    return 1
  fi
  echo verify
}

# Names of the assets that are not attached to release $1 yet.
missing_assets() {
  local present asset
  present=$(gh_call api "repos/$GH_REPO/releases/$1/assets?per_page=100" --paginate \
    --jq '.[] | select(.state == "uploaded") | .name') || return $?
  for asset in "${ASSETS[@]}"; do
    grep -qxF "$(basename "$asset")" <<< "$present" || echo "$asset"
  done
}

# Uploads $2 to release $1 by id (a fresh draft cannot always be found by its tag yet), replacing a broken upload.
upload_asset() {
  local name stale
  name=$(basename "$2")
  stale=$(gh_call api "repos/$GH_REPO/releases/$1/assets?per_page=100" --paginate \
    --jq ".[] | select(.name == \"$name\") | .id") || return $?
  for stale in $stale; do
    log "Deleting incomplete asset $name ($stale)"
    gh_call api -X DELETE "repos/$GH_REPO/releases/assets/$stale" > /dev/null || return $?
  done
  log "Uploading $name"
  gh_call api -X POST "https://uploads.github.com/repos/$GH_REPO/releases/$1/assets?name=$name" \
    -H 'Content-Type: application/octet-stream' --input "$2" > /dev/null || return $?
}

publish_once() {
  local release id draft mode='' missing files
  release=$(find_release) || return $?
  if [ -z "$release" ]; then
    mode=$(ensure_tag) || return $?
    log "Creating draft release $TAG"
    local target=()
    [ "$mode" = verify ] || target=(-f "target_commitish=$SHA")
    id=$(gh_call api -X POST "repos/$GH_REPO/releases" -f "tag_name=$TAG" "${target[@]}" -f "name=$TITLE" \
      -F "body=@$NOTES" -F draft=true --jq '.id') || return $?
    release="$id true"
  fi
  id=${release%% *}
  draft=${release#* }

  missing=$(missing_assets "$id") || return $?
  if [ -n "$missing" ]; then
    mapfile -t files <<< "$missing"
    local file
    for file in "${files[@]}"; do upload_asset "$id" "$file" || return $?; done
    missing=$(missing_assets "$id") || return $?
    [ -z "$missing" ] || { log "Assets are still missing: $missing"; return "$EXIT_TRANSIENT"; }
  fi

  if [ "$draft" = true ]; then
    [ -n "$mode" ] || mode=$(ensure_tag) || return $? # a draft left by an earlier run may have no tag yet
    log "Publishing release $TAG (id $id)"
    gh_call api -X PATCH "repos/$GH_REPO/releases/$id" -f "tag_name=$TAG" -f "name=$TITLE" -F "body=@$NOTES" \
      -F draft=false > /dev/null || return $?
  else
    log "Release $TAG is already published; to publish a new one bump <Version> in Directory.Build.props and AppVersion in installer_acad/PackageContents.xml."
  fi
  release=$(find_release) || return $?
  [ "${release#* }" = false ] || { log "Release $TAG is still a draft."; return "$EXIT_TRANSIENT"; }

  # Drafts duplicated by a create request that failed after being applied are not needed any more.
  local other
  while read -r other; do
    [ -n "$other" ] || continue
    log "Deleting duplicate draft release ${other%% *}"
    gh_call api -X DELETE "repos/$GH_REPO/releases/${other%% *}" > /dev/null || log "Could not delete it; delete it manually."
  done < <(list_releases | grep ' true$' || true)
}

for ((attempt = 1; ; attempt++)); do
  rc=0
  publish_once || rc=$?
  if [ "$rc" -eq 0 ]; then
    echo "Published: https://github.com/$GH_REPO/releases/tag/$TAG"
    exit 0
  fi
  if [ "$rc" -ne "$EXIT_TRANSIENT" ] || [ "$attempt" -ge "$ATTEMPTS" ]; then
    echo "::error::Release $TAG was not published (attempt $attempt of $ATTEMPTS, exit code $rc). The workflow can be re-run: it resumes a draft or adds missing assets." >&2
    exit 1
  fi
  log "Transient GitHub error, retrying in $((DELAY * attempt)) s (attempt $attempt of $ATTEMPTS)"
  sleep $((DELAY * attempt))
done
