#!/usr/bin/env bash
# Mirror dockers-x/cfui into this repository and decide what to build.
#
# Rules:
#   - Skip when upstream is unavailable, empty, missing core files, or shrank so
#     much that it looks wiped. Never delete local content because upstream is gone.
#   - Synced tree = upstream source + this repository's own .ci/,
#     .github/workflows/ and .github/dependabot.yml (taken verbatim from the
#     current main). Upstream changes under .github/workflows/ are intentionally
#     not copied: GITHUB_TOKEN cannot create or update workflow files, and this
#     repo has its own pipeline. Dependabot version updates are disabled here
#     because dependency upgrades are managed in the upstream repository.
#   - Main only receives fast-forward commits (parent = current main tip), so
#     branch protection can forbid force pushes and deletions.
#   - Tags are additive. New stable upstream tags are re-created as commits with
#     our own CI files, so pushing them never touches workflow files.
#   - Request an image build when a new stable tag appears, or when upstream main
#     has moved past the last successfully built source commit.
set -euo pipefail

UPSTREAM_REPO="${UPSTREAM_REPO:-dockers-x/cfui}"
UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/${UPSTREAM_REPO}.git}"
LOCAL_BRANCH="${LOCAL_BRANCH:-main}"
WORK_BRANCH="${WORK_BRANCH:-upstream-sync-work}"
TAG_BRANCH="${TAG_BRANCH:-upstream-tag-build}"
MIN_FILE_COUNT="${MIN_FILE_COUNT:-10}"
SHRINK_RATIO="${SHRINK_RATIO:-30}"
SHRINK_DROP_LIMIT="${SHRINK_DROP_LIMIT:-200}"
FORCE_BUILD="${FORCE_BUILD:-false}"
PROTECTED_PATHS=(
  ".ci"
  ".github/workflows"
  ".github/dependabot.yml"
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

stable_tags() {
  grep -E '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' || true
}

list_remote_tags() {
  git ls-remote --tags --refs "$1" 'v*' 2>/dev/null | awk '{print $2}' | sed 's#^refs/tags/##' | sort || true
}

restore_protected() {
  local p
  for p in "${PROTECTED_PATHS[@]}"; do
    if git cat-file -e "${EXPECTED_SHA}:${p}" 2>/dev/null; then
      rm -rf -- "$p"
      git checkout "$EXPECTED_SHA" -- "$p"
    fi
  done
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

# Fresh upstream tree, then re-apply this repository's protected files.
git checkout --quiet --force -B "$WORK_BRANCH" "$UPSTREAM_SHA"
restore_protected

MAIN_UPSTREAM_SHA="$UPSTREAM_SHA"
if [ -z "$PREV_SHA" ]; then
  # No sync marker yet: old trees must be treated as unbuilt.
  MAIN_UPSTREAM_SHA="$UPSTREAM_SHA"
fi

git add -A
NEW_TREE="$(git write-tree)"
OLD_TREE="$(git rev-parse "${EXPECTED_SHA}^{tree}")"
if [ "$NEW_TREE" != "$OLD_TREE" ]; then
  if [ "$UPSTREAM_SHA" != "$PREV_SHA" ]; then
    cat > .ci/last-sync.json <<EOF
{
  "upstream_repo": "${UPSTREAM_REPO}",
  "upstream_commit": "${UPSTREAM_SHA}",
  "file_count": ${FILE_COUNT},
  "synced_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
EOF
    git add .ci/last-sync.json
  fi
  NEW_TREE="$(git write-tree)"
  COMMIT="$(git commit-tree "$NEW_TREE" -p "$EXPECTED_SHA" -m "chore: sync ${UPSTREAM_REPO}@${UPSTREAM_SHA:0:8}")"
  if ! git push origin "${COMMIT}:refs/heads/${LOCAL_BRANCH}"; then
    log "Could not update ${LOCAL_BRANCH} (it moved during sync); will retry next run."
    skip push-rejected
  fi
  log "Synced ${LOCAL_BRANCH} to upstream ${UPSTREAM_SHA} (+ protected CI files)."
else
  log "${LOCAL_BRANCH} already contains this upstream tree."
  if [ -n "$PREV_SHA" ]; then
    MAIN_UPSTREAM_SHA="$PREV_SHA"
  fi
fi

# ---------------------------------------------------------------- tags & build
UPSTREAM_TAGS="$(list_remote_tags "$UPSTREAM_URL")"
ORIGIN_TAGS="$(list_remote_tags origin)"
LATEST_STABLE="$(printf '%s\n' "$UPSTREAM_TAGS" | stable_tags | sort -V | tail -n1)"
TAG_SOURCE_SHA=""
if [ -n "$LATEST_STABLE" ]; then
  if ! git fetch --no-tags "$UPSTREAM_URL" '+refs/tags/v*:refs/upstream-tags/v*' >/dev/null 2>&1; then
    git fetch --no-tags "$UPSTREAM_URL" "+refs/tags/${LATEST_STABLE}:refs/upstream-tags/${LATEST_STABLE}" >/dev/null 2>&1 \
      || log "Warning: could not fetch upstream tag ${LATEST_STABLE}."
  fi
  TAG_SOURCE_SHA="$(git rev-parse -q --verify "refs/upstream-tags/${LATEST_STABLE}^{commit}" 2>/dev/null || true)"
fi
log "Latest upstream stable tag: ${LATEST_STABLE:-none}; source commit: ${TAG_SOURCE_SHA:-unknown}"

tag_on_origin() { printf '%s\n' "$ORIGIN_TAGS" | grep -qx "$1"; }

# Re-create a brand new upstream stable tag on top of our own protected files.
# The tag tree keeps the exact workflow blobs of main, so GITHUB_TOKEN accepts it.
if [ -n "$LATEST_STABLE" ] && ! tag_on_origin "$LATEST_STABLE"; then
  if [ -n "$TAG_SOURCE_SHA" ]; then
    log "Creating tag ${LATEST_STABLE} from upstream ${TAG_SOURCE_SHA:0:8} (+ protected CI files)"
    git checkout --quiet --force -B "$TAG_BRANCH" "$TAG_SOURCE_SHA"
    restore_protected
    git add -A
    if ! git diff --cached --quiet; then
      git commit --quiet -m "chore: release ${LATEST_STABLE} from ${UPSTREAM_REPO}@${TAG_SOURCE_SHA:0:8}"
    fi
    git tag -f "$LATEST_STABLE" HEAD
    if git push origin "refs/tags/${LATEST_STABLE}:refs/tags/${LATEST_STABLE}"; then
      log "Pushed tag ${LATEST_STABLE}"
    else
      log "Warning: could not push tag ${LATEST_STABLE}; will retry next run."
    fi
  else
    log "Warning: upstream tag ${LATEST_STABLE} not fetched; will retry next run."
  fi
  ORIGIN_TAGS="$(list_remote_tags origin)"
fi

LAST_STABLE_TAG=""
LAST_BUILT_COMMIT=""
if git cat-file -e "${EXPECTED_SHA}:.ci/last-built.json" 2>/dev/null; then
  LB_JSON="$(git show "${EXPECTED_SHA}:.ci/last-built.json")"
  LAST_STABLE_TAG="$(printf '%s' "$LB_JSON" | sed -n 's/.*"last_stable_tag": *"\([^"]*\)".*/\1/p' | head -n1)"
  LAST_BUILT_COMMIT="$(printf '%s' "$LB_JSON" | sed -n 's/.*"last_built_commit": *"\([0-9a-f]*\)".*/\1/p' | head -n1)"
fi
log "Last stable image: ${LAST_STABLE_TAG:-none}; last built commit: ${LAST_BUILT_COMMIT:-none}"

BUILD=false
REF=""
VERSION=""
SOURCE_COMMIT=""

if [ "$FORCE_BUILD" = "true" ]; then
  if [ -n "$LATEST_STABLE" ] && tag_on_origin "$LATEST_STABLE"; then
    BUILD=true; REF="refs/tags/${LATEST_STABLE}"; VERSION="$LATEST_STABLE"; SOURCE_COMMIT="${TAG_SOURCE_SHA:-$MAIN_UPSTREAM_SHA}"
  else
    BUILD=true; REF="$LOCAL_BRANCH"; VERSION="main"; SOURCE_COMMIT="$MAIN_UPSTREAM_SHA"
  fi
elif [ -n "$LATEST_STABLE" ] && tag_on_origin "$LATEST_STABLE" && [ -n "$TAG_SOURCE_SHA" ] && [ "$LAST_STABLE_TAG" != "$LATEST_STABLE" ]; then
  BUILD=true; REF="refs/tags/${LATEST_STABLE}"; VERSION="$LATEST_STABLE"; SOURCE_COMMIT="$TAG_SOURCE_SHA"
elif [ -n "$MAIN_UPSTREAM_SHA" ] && [ "$LAST_BUILT_COMMIT" != "$MAIN_UPSTREAM_SHA" ]; then
  BUILD=true; REF="$LOCAL_BRANCH"; VERSION="main"; SOURCE_COMMIT="$MAIN_UPSTREAM_SHA"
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
