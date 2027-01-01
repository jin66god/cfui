#!/usr/bin/env bash
# Mirror dockers-x/cfui into this repository.
#
# Rules:
#   - Skip when upstream is unavailable, empty, missing core files, or shrank so
#     much that it looks wiped. Never delete local content because upstream is gone.
#   - Fork content = upstream main + protected CI files listed below.
#   - Tags are additive: push new upstream v* tags, never delete or move tags.
#   - Request an image build when a new stable tag appears, or when upstream main
#     has moved past the last successfully built source commit.
set -euo pipefail

UPSTREAM_REPO="${UPSTREAM_REPO:-dockers-x/cfui}"
UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/${UPSTREAM_REPO}.git}"
LOCAL_BRANCH="${LOCAL_BRANCH:-main}"
WORK_BRANCH="${WORK_BRANCH:-upstream-sync-work}"
MIN_FILE_COUNT="${MIN_FILE_COUNT:-10}"
SHRINK_RATIO="${SHRINK_RATIO:-30}"
SHRINK_DROP_LIMIT="${SHRINK_DROP_LIMIT:-200}"
FORCE_BUILD="${FORCE_BUILD:-false}"
PROTECTED_PATHS=(
  ".ci"
  ".github/workflows/upstream-sync.yml"
  ".github/workflows/docker-multiarch.yml"
)

log() { printf '%s\n' "$*" >&2; }
emit() { printf '%s=%s\n' "$1" "$2" >> "${GITHUB_OUTPUT:-/dev/null}"; }
skip() {
  log "Skip: $1"
  emit build false
  emit ref ""
  emit version ""
  emit source_commit ""
  emit update_latest false
  emit skipped_reason "$1"
  exit 0
}

git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"

git fetch --no-tags origin "refs/heads/${LOCAL_BRANCH}:refs/remotes/origin/${LOCAL_BRANCH}"
EXPECTED_SHA="$(git rev-parse "refs/remotes/origin/${LOCAL_BRANCH}")"
log "Current ${LOCAL_BRANCH}: ${EXPECTED_SHA}"

# ---------------------------------------------------------------- upstream main
if ! git fetch --no-tags "$UPSTREAM_URL" "+refs/heads/main:refs/remotes/upstream/main" 2>/dev/null; then
  skip upstream-unavailable
fi
UPSTREAM_SHA="$(git rev-parse refs/remotes/upstream/main)"
FILE_COUNT="$(git ls-tree -r --name-only "$UPSTREAM_SHA" | wc -l | tr -d '[:space:]')"
log "Upstream ${UPSTREAM_REPO}@${UPSTREAM_SHA} file_count=${FILE_COUNT}"

if [ "$FILE_COUNT" -lt "$MIN_FILE_COUNT" ]; then
  skip upstream-empty
fi
for core in go.mod main.go Dockerfile; do
  if ! git cat-file -e "${UPSTREAM_SHA}:${core}" 2>/dev/null; then
    log "Upstream is missing core file: ${core}"
    skip upstream-core-missing
  fi
done

PREV_SHA=""
PREV_COUNT=""
if git cat-file -e "${EXPECTED_SHA}:.ci/last-sync.json" 2>/dev/null; then
  PREV_JSON="$(git show "${EXPECTED_SHA}:.ci/last-sync.json")"
  PREV_SHA="$(printf '%s' "$PREV_JSON" | sed -n 's/.*"upstream_commit": *"\([0-9a-f]*\)".*/\1/p' | head -n1)"
  PREV_COUNT="$(printf '%s' "$PREV_JSON" | sed -n 's/.*"file_count": *\([0-9][0-9]*\).*/\1/p' | head -n1)"
fi
if [ -n "$PREV_COUNT" ] && [ "$PREV_COUNT" -gt 0 ]; then
  FLOOR=$(( PREV_COUNT * SHRINK_RATIO / 100 ))
  DROP=$(( PREV_COUNT - FILE_COUNT ))
  if [ "$FILE_COUNT" -lt "$FLOOR" ] || [ "$DROP" -gt "$SHRINK_DROP_LIMIT" ]; then
    log "Upstream file count dropped from ${PREV_COUNT} to ${FILE_COUNT}; refusing to sync."
    skip upstream-shrunk
  fi
fi

# Fresh upstream tree, then re-apply our protected CI files from current main.
git checkout --quiet -B "$WORK_BRANCH" "$UPSTREAM_SHA"
RESTORE=()
for p in "${PROTECTED_PATHS[@]}"; do
  if git cat-file -e "${EXPECTED_SHA}:${p}" 2>/dev/null; then
    RESTORE+=("$p")
  fi
done
if [ "${#RESTORE[@]}" -gt 0 ]; then
  git checkout "$EXPECTED_SHA" -- "${RESTORE[@]}"
fi

if [ "$UPSTREAM_SHA" != "$PREV_SHA" ]; then
  cat > .ci/last-sync.json <<EOF
{
  "upstream_repo": "${UPSTREAM_REPO}",
  "upstream_commit": "${UPSTREAM_SHA}",
  "file_count": ${FILE_COUNT},
  "synced_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
EOF
fi

git add -A
NEW_TREE="$(git write-tree)"
OLD_TREE="$(git rev-parse "${EXPECTED_SHA}^{tree}")"
if [ "$NEW_TREE" != "$OLD_TREE" ]; then
  git commit --quiet -m "chore: sync ${UPSTREAM_REPO}@${UPSTREAM_SHA:0:8}"
  if ! git push --force-with-lease="refs/heads/${LOCAL_BRANCH}:${EXPECTED_SHA}" origin "HEAD:refs/heads/${LOCAL_BRANCH}"; then
    log "Could not update ${LOCAL_BRANCH} (it moved during sync); will retry next run."
    skip push-rejected
  fi
  log "Synced ${LOCAL_BRANCH} to upstream ${UPSTREAM_SHA} (+ protected CI files)."
else
  log "${LOCAL_BRANCH} already contains this upstream tree."
fi

# ---------------------------------------------------------------- upstream tags
# Tags only ever get added. Existing local tags are never deleted or overwritten
# on the remote, even if upstream removes one.
git fetch --no-tags "$UPSTREAM_URL" '+refs/tags/v*:refs/tags/v*' >/dev/null 2>&1 \
  || log "Warning: fetching upstream tag objects failed."

list_remote_tags() {
  git ls-remote --tags --refs "$1" 'v*' | awk '{print $2}' | sed 's#^refs/tags/##' | sort
}
UPSTREAM_TAGS="$(list_remote_tags "$UPSTREAM_URL" || true)"
ORIGIN_TAGS_BEFORE="$(list_remote_tags origin || true)"
MISSING_TAGS="$(comm -23 \
  <(printf '%s\n' "$UPSTREAM_TAGS" | sed '/^$/d') \
  <(printf '%s\n' "$ORIGIN_TAGS_BEFORE" | sed '/^$/d'))"

if [ -n "$MISSING_TAGS" ]; then
  PUSH_REFS=()
  while IFS= read -r t; do
    [ -z "$t" ] && continue
    PUSH_REFS+=("refs/tags/${t}:refs/tags/${t}")
  done <<< "$MISSING_TAGS"
  log "Pushing ${#PUSH_REFS[@]} new upstream tag(s)"
  if ! git push origin "${PUSH_REFS[@]}"; then
    log "Batch tag push failed; retrying one by one."
    for r in "${PUSH_REFS[@]}"; do
      git push origin "$r" || log "Tag push failed: $r"
    done
  fi
fi
ORIGIN_TAGS_NOW="$(list_remote_tags origin || true)"

# ---------------------------------------------------------------- build decision
stable_tags() {
  printf '%s\n' "$1" \
    | grep -E '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' || true
}
LATEST_STABLE="$(stable_tags "$UPSTREAM_TAGS" | sort -V | tail -n1)"

LAST_STABLE_TAG=""
LAST_BUILT_COMMIT=""
if git cat-file -e "${EXPECTED_SHA}:.ci/last-built.json" 2>/dev/null; then
  LB_JSON="$(git show "${EXPECTED_SHA}:.ci/last-built.json")"
  LAST_STABLE_TAG="$(printf '%s' "$LB_JSON" | sed -n 's/.*"last_stable_tag": *"\([^"]*\)".*/\1/p' | head -n1)"
  LAST_BUILT_COMMIT="$(printf '%s' "$LB_JSON" | sed -n 's/.*"last_built_commit": *"\([0-9a-f]*\)".*/\1/p' | head -n1)"
fi
log "Latest stable upstream tag: ${LATEST_STABLE:-none}; last stable image: ${LAST_STABLE_TAG:-none}; last built commit: ${LAST_BUILT_COMMIT:-none}"

tag_on_origin() { printf '%s\n' "$ORIGIN_TAGS_NOW" | grep -qx "$1"; }
TAG_COMMIT=""
if [ -n "$LATEST_STABLE" ] && tag_on_origin "$LATEST_STABLE"; then
  TAG_COMMIT="$(git rev-list -n1 "refs/tags/${LATEST_STABLE}")"
fi

BUILD=false
REF=""
VERSION=""
SOURCE_COMMIT=""

if [ "$FORCE_BUILD" = "true" ]; then
  if [ -n "$TAG_COMMIT" ]; then
    BUILD=true; REF="refs/tags/${LATEST_STABLE}"; VERSION="$LATEST_STABLE"; SOURCE_COMMIT="$TAG_COMMIT"
  else
    BUILD=true; REF="$LOCAL_BRANCH"; VERSION="main"; SOURCE_COMMIT="$UPSTREAM_SHA"
  fi
elif [ -n "$TAG_COMMIT" ] && [ "$LAST_STABLE_TAG" != "$LATEST_STABLE" ]; then
  BUILD=true; REF="refs/tags/${LATEST_STABLE}"; VERSION="$LATEST_STABLE"; SOURCE_COMMIT="$TAG_COMMIT"
elif [ "$LAST_BUILT_COMMIT" != "$UPSTREAM_SHA" ]; then
  BUILD=true; REF="$LOCAL_BRANCH"; VERSION="main"; SOURCE_COMMIT="$UPSTREAM_SHA"
fi

if [ "$BUILD" = "true" ]; then
  log "Image build needed: ref=${REF} version=${VERSION} source_commit=${SOURCE_COMMIT}"
else
  log "No image build needed."
fi
emit build "$BUILD"
emit ref "$REF"
emit version "$VERSION"
emit source_commit "$SOURCE_COMMIT"
emit update_latest "$BUILD"
emit skipped_reason ""
