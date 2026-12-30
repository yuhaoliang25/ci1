#!/usr/bin/env bash
set -euo pipefail
set +x

SOURCE_REPOSITORY="yuhaoliang25/ai-collaboration-framework"
SOURCE_BRANCH="agent/wp013-html-preview-runner-20261228-2351"
HTML_ROOT="AI_INSTRUCTIONS/skills/visual-production/html-authoring"
HTML_SOURCE_PATH="${HTML_ROOT}/examples/static-visual/index.html"
SOURCE_DIR="${RUNNER_TEMP}/wp013-source"
RUN_DIR="${RUNNER_TEMP}/wp013-private-run"
PACKAGE_DIR="${SOURCE_DIR}/${HTML_ROOT}"
GIT_LOG="${RUN_DIR}/git.log"
NPM_LOG="${RUN_DIR}/npm-ci.log"
PREVIEW_LOG="${RUN_DIR}/preview-run.log"
STATUS_FILE="${RUN_DIR}/status.json"
PLAYWRIGHT_IMAGE="${PLAYWRIGHT_IMAGE:?PLAYWRIGHT_IMAGE must be set}"

mkdir -p "$RUN_DIR"

read_source_sha() {
  python3 - "$GITHUB_WORKSPACE/.github/wp013-private-preview-request.json" <<'PY'
import json
import re
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    request = json.load(handle)
sha = request.get("source_sha", "")
if not isinstance(sha, str) or not re.fullmatch(r"[0-9a-f]{40}", sha):
    raise SystemExit("Invalid source_sha in private preview request.")
print(sha)
PY
}

SOURCE_SHA="$(read_source_sha)"

require_source_checkout() {
  if [[ ! -d "$SOURCE_DIR/.git" ]]; then
    echo "Exact private source checkout is unavailable." >&2
    exit 2
  fi
  local checked_out_sha
  checked_out_sha="$(git -C "$SOURCE_DIR" rev-parse HEAD 2>/dev/null || true)"
  if [[ "$checked_out_sha" != "$SOURCE_SHA" ]]; then
    echo "Private source checkout does not match the requested SHA." >&2
    exit 2
  fi
}

make_askpass() {
  local askpass="$RUN_DIR/git-askpass.sh"
  cat >"$askpass" <<'ASKPASS'
#!/usr/bin/env bash
case "$1" in
  *Username*) printf '%s\n' "x-access-token" ;;
  *Password*) printf '%s\n' "$REPOS_READ_TOKEN" ;;
  *) exit 1 ;;
esac
ASKPASS
  chmod 700 "$askpass"
  export GIT_ASKPASS="$askpass"
  export GIT_TERMINAL_PROMPT=0
}

fetch_source() {
  if [[ -z "${REPOS_READ_TOKEN:-}" ]]; then
    echo "Private source retrieval is not configured." >&2
    exit 2
  fi
  rm -rf "$SOURCE_DIR"
  mkdir -p "$SOURCE_DIR"
  make_askpass
  git init -q "$SOURCE_DIR"
  git -C "$SOURCE_DIR" remote add origin "https://github.com/${SOURCE_REPOSITORY}.git"
  if ! git -C "$SOURCE_DIR" fetch --depth=1 origin "refs/heads/${SOURCE_BRANCH}" >"$GIT_LOG" 2>&1; then
    echo "Private source retrieval failed; diagnostics are withheld from public logs." >&2
    exit 2
  fi
  local fetched_sha
  fetched_sha="$(git -C "$SOURCE_DIR" rev-parse FETCH_HEAD 2>/dev/null || true)"
  if [[ "$fetched_sha" != "$SOURCE_SHA" ]]; then
    echo "Private source branch moved; requested SHA was not retrieved." >&2
    exit 2
  fi
  if ! git -C "$SOURCE_DIR" checkout --detach "$SOURCE_SHA" >>"$GIT_LOG" 2>&1; then
    echo "Exact private source checkout failed; diagnostics are withheld from public logs." >&2
    exit 2
  fi
  require_source_checkout
  rm -f "$RUN_DIR/git-askpass.sh"
  unset GIT_ASKPASS GIT_TERMINAL_PROMPT
  echo "Exact private source SHA retrieved."
}

install_dependencies() {
  require_source_checkout
  if [[ "$(node --version)" != "v24.22.3" ]]; then
    echo "The host Node runtime does not match the pinned Node 24.22.3 version." >&2
    exit 2
  fi
  if ! (cd "$PACKAGE_DIR" && npm ci --ignore-scripts --no-audit --no-fund) >"$NPM_LOG" 2>&1; then
    echo "Locked dependency installation failed; diagnostics are withheld from public logs." >&2
    exit 1
  fi
  echo "Locked dependencies installed with lifecycle scripts disabled."
}

run_preview() {
  require_source_checkout
  if [[ ! -d "$PACKAGE_DIR/node_modules/playwright" ]]; then
    echo "Pinned Playwright dependencies are unavailable." >&2
    exit 2
  fi

  local node_bin node_root preview_status report_status
  node_bin="$(readlink -f "$(command -v node)")"
  node_root="$(dirname "$(dirname "$node_bin")")"
  if [[ ! -x "$node_root/bin/node" ]]; then
    echo "The pinned host Node runtime cannot be mounted into the browser container." >&2
    exit 2
  fi

  set +e
  docker run --rm --network none --sysctl net.ipv6.conf.all.disable_ipv6=1 --sysctl net.ipv6.conf.default.disable_ipv6=1 --shm-size=1g \
    --volume "$SOURCE_DIR:/work" \
    --volume "$node_root:/node24:ro" \
    --workdir /work \
    --env GITHUB_WORKSPACE=/work \
    --env HTML_ROOT="$HTML_ROOT" \
    --env HTML_SOURCE_PATH="$HTML_SOURCE_PATH" \
    --env SOURCE_COMMIT="$SOURCE_SHA" \
    --env PREVIEW_RUNNER_USER=pwuser \
    --env PREVIEW_NODE_BIN=/node24/bin/node \
    --env PREVIEW_NETWORK_ISOLATION_MODE=docker-network-none \
    --env PLAYWRIGHT_BROWSERS_PATH=/ms-playwright \
    "$PLAYWRIGHT_IMAGE" \
    bash -euo pipefail -c '
      mkdir -p "$GITHUB_WORKSPACE/artifacts"
      chown pwuser:pwuser "$GITHUB_WORKSPACE/artifacts"
      chown pwuser:pwuser "$GITHUB_WORKSPACE/$HTML_ROOT/tests"
      bash "$HTML_ROOT/scripts/run-isolated-preview.sh"
    ' >"$PREVIEW_LOG" 2>&1
  preview_status=$?
  set -e

  report_status="MISSING"
  if [[ -f "$SOURCE_DIR/artifacts/html-preview/report.json" ]]; then
    report_status="$(python3 - "$SOURCE_DIR/artifacts/html-preview/report.json" "$SOURCE_SHA" <<'PY'
import json
import sys
from pathlib import Path

report_path = Path(sys.argv[1])
expected_sha = sys.argv[2]
with report_path.open(encoding="utf-8") as handle:
    report = json.load(handle)

if report.get("source", {}).get("commit") != expected_sha:
    print("SOURCE_SHA_MISMATCH")
elif report.get("checks", {}).get("networkIsolation") != "PASS":
    print("NETWORK_ISOLATION_FAIL")
elif report.get("status") != "PASS":
    print(report.get("status", "UNKNOWN"))
elif report.get("visualReview") != "VISUAL_REVIEW_PENDING":
    print("VISUAL_REVIEW_STATE_INVALID")
else:
    required = {"screenshots/desktop.png", "screenshots/tablet.png", "screenshots/mobile.png"}
    if not required.issubset(set(report.get("screenshots", []))):
        print("SCREENSHOT_SET_INCOMPLETE")
    elif not all((report_path.parent / item).is_file() for item in required):
        print("SCREENSHOT_FILE_MISSING")
    elif len(report.get("viewports", [])) != 3:
        print("VIEWPORT_SET_INCOMPLETE")
    else:
        print("PASS")
PY
)"
  fi

  python3 - "$STATUS_FILE" "$SOURCE_SHA" "$preview_status" "$report_status" <<'PY'
import json
import sys

payload = {
    "source_sha": sys.argv[2],
    "preview_exit_code": int(sys.argv[3]),
    "report_status": sys.argv[4],
}
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump(payload, handle, indent=2)
    handle.write("\n")
PY

  if [[ "$preview_status" -ne 0 || "$report_status" != "PASS" ]]; then
    echo "WP-013 browser validation did not pass; diagnostics are being returned privately." >&2
    exit 1
  fi
  echo "WP-013 Node / browser validation completed successfully."
}

return_private_artifact() {
  if [[ -z "${REPOS_READ_TOKEN:-}" ]]; then
    echo "Private artifact return is not configured." >&2
    exit 2
  fi
  require_source_checkout

  local bundle_dir zip_path artifact_branch artifact_path readable_dir zip_sha local_commit remote_commit remote_zip_sha
  bundle_dir="$RUN_DIR/bundle"
  zip_path="$RUN_DIR/wp013-private-preview-${SOURCE_SHA:0:12}-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}.zip"
  artifact_branch="artifacts/wp013-preview-${SOURCE_SHA:0:12}-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}"
  artifact_path=".wp013-artifacts/wp013-private-preview-${SOURCE_SHA:0:12}-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}.zip"
  readable_dir=".wp013-artifacts/wp013-preview-${SOURCE_SHA:0:12}-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}"

  rm -rf "$bundle_dir"
  mkdir -p "$bundle_dir"
  if [[ -d "$SOURCE_DIR/artifacts/html-preview" ]]; then
    cp -a "$SOURCE_DIR/artifacts/html-preview" "$bundle_dir/html-preview"
  fi
  for log_file in "$GIT_LOG" "$NPM_LOG" "$PREVIEW_LOG"; do
    if [[ -f "$log_file" ]]; then
      cp "$log_file" "$bundle_dir/$(basename "$log_file")"
    fi
  done
  if [[ -f "$STATUS_FILE" ]]; then
    cp "$STATUS_FILE" "$bundle_dir/status.json"
  fi

  python3 - "$bundle_dir/manifest.json" "$SOURCE_SHA" "$GITHUB_RUN_ID" "$GITHUB_RUN_ATTEMPT" "$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID" <<'PY'
import json
import sys

payload = {
    "source_repository": "yuhaoliang25/ai-collaboration-framework",
    "source_sha": sys.argv[2],
    "ci1_run_id": sys.argv[3],
    "ci1_run_attempt": sys.argv[4],
    "ci1_run_url": sys.argv[5],
    "artifact_visibility": "private-source-repository-branch",
    "visual_review": "VISUAL_REVIEW_PENDING",
}
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump(payload, handle, indent=2)
    handle.write("\n")
PY

  python3 - "$bundle_dir" "$zip_path" <<'PY'
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile
import sys

root = Path(sys.argv[1])
archive_path = Path(sys.argv[2])
with ZipFile(archive_path, "w", compression=ZIP_DEFLATED, compresslevel=6) as archive:
    for item in sorted(root.rglob("*")):
        if item.is_file():
            archive.write(item, item.relative_to(root).as_posix())
PY

  zip_sha="$(sha256sum "$zip_path" | awk '{print $1}')"
  mkdir -p "$SOURCE_DIR/$readable_dir"
  cp "$zip_path" "$SOURCE_DIR/$artifact_path"
  if [[ -f "$bundle_dir/manifest.json" ]]; then
    cp "$bundle_dir/manifest.json" "$SOURCE_DIR/$readable_dir/manifest.json"
  fi
  if [[ -f "$STATUS_FILE" ]]; then
    cp "$STATUS_FILE" "$SOURCE_DIR/$readable_dir/status.json"
  fi
  if [[ -f "$SOURCE_DIR/artifacts/html-preview/report.json" ]]; then
    cp "$SOURCE_DIR/artifacts/html-preview/report.json" "$SOURCE_DIR/$readable_dir/report.json"
  fi
  if [[ -d "$SOURCE_DIR/artifacts/html-preview/screenshots" ]]; then
    cp -a "$SOURCE_DIR/artifacts/html-preview/screenshots" "$SOURCE_DIR/$readable_dir/screenshots"
  fi
  make_askpass

  if ! git -C "$SOURCE_DIR" switch -c "$artifact_branch" >"$GIT_LOG" 2>&1; then
    echo "Private artifact branch creation failed; diagnostics are withheld from public logs." >&2
    exit 2
  fi
  git -C "$SOURCE_DIR" add -f "$artifact_path" "$readable_dir" >>"$GIT_LOG" 2>&1
  if ! git -C "$SOURCE_DIR" -c user.name="github-actions[bot]" -c user.email="41898282+github-actions[bot]@users.noreply.github.com" commit -m "Store private WP-013 preview artifact for ${SOURCE_SHA}" >>"$GIT_LOG" 2>&1; then
    echo "Private artifact commit failed; diagnostics are withheld from public logs." >&2
    exit 2
  fi

  local_commit="$(git -C "$SOURCE_DIR" rev-parse HEAD)"
  if ! git -C "$SOURCE_DIR" push origin "HEAD:refs/heads/$artifact_branch" >"$GIT_LOG" 2>&1; then
    echo "Private artifact push failed; no public artifact was created." >&2
    exit 2
  fi
  remote_commit="$(git -C "$SOURCE_DIR" ls-remote origin "refs/heads/$artifact_branch" 2>/dev/null | awk 'NR==1 {print $1}')"
  if [[ -z "$remote_commit" || "$remote_commit" != "$local_commit" ]]; then
    echo "Private artifact branch readback did not match the pushed commit." >&2
    exit 2
  fi
  if ! git -C "$SOURCE_DIR" fetch --depth=1 origin "refs/heads/$artifact_branch" >"$GIT_LOG" 2>&1; then
    echo "Private artifact readback fetch failed." >&2
    exit 2
  fi
  remote_zip_sha="$(git -C "$SOURCE_DIR" show "FETCH_HEAD:$artifact_path" | sha256sum | awk '{print $1}')"
  if [[ "$remote_zip_sha" != "$zip_sha" ]]; then
    echo "Private artifact ZIP hash did not match the uploaded file." >&2
    exit 2
  fi
  for relative_file in "$readable_dir/manifest.json" "$readable_dir/status.json" "$readable_dir/report.json" "$readable_dir/screenshots/desktop.png" "$readable_dir/screenshots/tablet.png" "$readable_dir/screenshots/mobile.png"; do
    if [[ -f "$SOURCE_DIR/$relative_file" ]]; then
      expected_file_sha="$(sha256sum "$SOURCE_DIR/$relative_file" | awk '{print $1}')"
      remote_file_sha="$(git -C "$SOURCE_DIR" show "FETCH_HEAD:$relative_file" | sha256sum | awk '{print $1}')"
      if [[ "$remote_file_sha" != "$expected_file_sha" ]]; then
        echo "Private artifact file readback hash mismatch." >&2
        exit 2
      fi
    fi
  done

  rm -f "$RUN_DIR/git-askpass.sh"
  unset GIT_ASKPASS GIT_TERMINAL_PROMPT REPOS_READ_TOKEN
  {
    echo "## WP-013 private preview return"
    echo ""
    echo "- Source SHA: $SOURCE_SHA"
    echo "- Private artifact branch: $artifact_branch"
    echo "- Private artifact commit: $remote_commit"
    echo "- ZIP SHA-256: $zip_sha"
    echo "- Artifact ZIP path: $artifact_path"
    echo "- Readable report / screenshots path: $readable_dir"
    echo "- Visual review: PENDING"
  } >>"$GITHUB_STEP_SUMMARY"
  echo "Private WP-013 artifact returned and verified."
  echo "Private artifact branch: $artifact_branch"
  echo "Private artifact commit: $remote_commit"
  echo "Private artifact SHA-256: $zip_sha"
}

case "${1:-}" in
  fetch) fetch_source ;;
  install) install_dependencies ;;
  preview) run_preview ;;
  return) return_private_artifact ;;
  *)
    echo "Usage: $0 {fetch|install|preview|return}" >&2
    exit 2
    ;;
esac
