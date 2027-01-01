#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKFLOW_FILE="${REPO_ROOT}/.github/workflows/build.yml"
ALLOWED_SIGNERS_FILE="${REPO_ROOT}/.github/grapheneos_allowed_signers"

if [ ! -s "${ALLOWED_SIGNERS_FILE}" ]; then
  echo "FAIL: Pinned allowed_signers file missing or empty: ${ALLOWED_SIGNERS_FILE}" >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

STEP_SH="${TMP_DIR}/step.sh"

extract_step() {
  if command -v yq >/dev/null 2>&1; then
    if yq --version 2>&1 | grep -qi "mikefarah\|version v"; then
      yq eval '.jobs.build.steps[] | select(.name == "Sync GrapheneOS source tree") | .run' "${WORKFLOW_FILE}" > "${STEP_SH}"
    else
      yq -r '.jobs.build.steps[] | select(.name == "Sync GrapheneOS source tree") | .run' "${WORKFLOW_FILE}" > "${STEP_SH}"
    fi
  elif python3 -c "import yaml" >/dev/null 2>&1; then
    python3 - "${WORKFLOW_FILE}" > "${STEP_SH}" <<'PY'
import sys, yaml
with open(sys.argv[1], "r", encoding="utf-8") as f:
    doc = yaml.safe_load(f)
for step in doc["jobs"]["build"]["steps"]:
    if step.get("name") == "Sync GrapheneOS source tree":
        sys.stdout.write(step["run"])
        break
PY
  else
    echo "FAIL: Neither yq nor python3+PyYAML is available to extract workflow step" >&2
    exit 1
  fi
}

extract_step

if [ ! -s "${STEP_SH}" ]; then
  echo "FAIL: Could not extract 'Sync GrapheneOS source tree' step from ${WORKFLOW_FILE}" >&2
  exit 1
fi

# Generate ephemeral trusted and untrusted ED25519 SSH signing keys
ssh-keygen -q -t ed25519 -N "" -f "${TMP_DIR}/trusted_key" -C "contact@grapheneos.org"
ssh-keygen -q -t ed25519 -N "" -f "${TMP_DIR}/untrusted_key" -C "attacker@example.com"

# Build a local bare manifest repository with various tag scenarios
WORK_REPO="${TMP_DIR}/work-manifest"
BARE_REPO="${TMP_DIR}/manifest.git"
git init -q -b main "${WORK_REPO}"
git -C "${WORK_REPO}" config user.name "Test Author"
git -C "${WORK_REPO}" config user.email "contact@grapheneos.org"
git -C "${WORK_REPO}" config gpg.format ssh

echo "<manifest/>" > "${WORK_REPO}/default.xml"
git -C "${WORK_REPO}" add default.xml
git -C "${WORK_REPO}" commit -q -m "Initial manifest"

# 1. Trusted SSH-signed tag on commit 1
git -C "${WORK_REPO}" -c "user.signingkey=${TMP_DIR}/trusted_key" \
  tag -s "2026040300-trusted" -m "Trusted signed tag"

# 2. Untrusted SSH-signed tag on commit 1
git -C "${WORK_REPO}" -c "user.signingkey=${TMP_DIR}/untrusted_key" \
  tag -s "2026040300-untrusted-marker" -m "Untrusted signed tag"

# 3. Unsigned annotated tag on commit 1
git -C "${WORK_REPO}" tag -a "2026040300-unsigned" -m "Unsigned annotated tag"

# 4. Lightweight tag on commit 1
git -C "${WORK_REPO}" tag "2026040300-lightweight"

# 5. Extra unsigned commit ahead of the trusted signed tag on main
echo "<!-- extra commit -->" >> "${WORK_REPO}/default.xml"
git -C "${WORK_REPO}" add default.xml
git -C "${WORK_REPO}" commit -q -m "Unsigned commit ahead of signed tag"

git clone -q --bare "${WORK_REPO}" "${BARE_REPO}"

# Prepare a temporary workspace with the ephemeral trusted key for the positive test
TRUSTED_WS="${TMP_DIR}/trusted-ws"
mkdir -p "${TRUSTED_WS}/.github"
printf 'contact@grapheneos.org %s\n' "$(cat "${TMP_DIR}/trusted_key.pub")" \
  > "${TRUSTED_WS}/.github/grapheneos_allowed_signers"

# Create stub bin directory with repo and curl stubs
STUB_BIN="${TMP_DIR}/bin"
mkdir -p "${STUB_BIN}"

cat > "${STUB_BIN}/curl" <<'EOF'
#!/usr/bin/env bash
echo "STUB_ERROR: curl should not be invoked during tag verification" >&2
if [ -n "${CURL_MARKER:-}" ]; then
  touch "${CURL_MARKER}"
fi
exit 99
EOF
chmod +x "${STUB_BIN}/curl"

cat > "${STUB_BIN}/repo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
subcmd="${1:-}"
shift || true
case "${subcmd}" in
  init)
    ref=""
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -b)
          ref="$2"
          shift 2
          ;;
        -u)
          shift 2
          ;;
        *)
          shift
          ;;
      esac
    done
    mkdir -p .repo
    git clone -q "${STUB_BARE_REPO}" .repo/manifests
    checkout_ref="${STUB_CHECKOUT_REF:-${ref}}"
    git -C .repo/manifests checkout -q --detach "${checkout_ref}"
    ;;
  sync)
    if [ -n "${SYNC_MARKER:-}" ]; then
      touch "${SYNC_MARKER}"
    fi
    ;;
  *)
    echo "Unexpected repo subcommand: ${subcmd}" >&2
    exit 1
    ;;
esac
EOF
chmod +x "${STUB_BIN}/repo"

run_case() {
  local name="$1"
  local tag="$2"
  local ws="$3"
  local expect_exit="$4"
  local checkout_override="${5:-}"

  local case_dir="${TMP_DIR}/case-${name}"
  local case_home="${case_dir}/home"
  local sync_marker="${case_dir}/repo_sync_called"
  local curl_marker="${case_dir}/curl_called"
  mkdir -p "${case_home}"

  local rc=0
  local output
  output="$(
    env -i \
      PATH="${STUB_BIN}:/usr/bin:/bin" \
      HOME="${case_home}" \
      GITHUB_WORKSPACE="${ws}" \
      TAG="${tag}" \
      STUB_BARE_REPO="${BARE_REPO}" \
      STUB_CHECKOUT_REF="${checkout_override}" \
      SYNC_MARKER="${sync_marker}" \
      CURL_MARKER="${curl_marker}" \
      bash -e "${STEP_SH}" 2>&1
  )" || rc=$?

  if [ -f "${curl_marker}" ]; then
    echo "FAIL [${name}]: curl was unexpectedly invoked" >&2
    echo "${output}" >&2
    exit 1
  fi

  if [ "${expect_exit}" = "fail" ]; then
    if [ "${rc}" -eq 0 ]; then
      echo "FAIL [${name}]: expected non-zero exit code, got 0" >&2
      echo "${output}" >&2
      exit 1
    fi
    if [ -f "${sync_marker}" ]; then
      echo "FAIL [${name}]: repo sync was reached despite verification failure" >&2
      echo "${output}" >&2
      exit 1
    fi
    echo "PASS [${name}]: rejected (exit ${rc}) before repo sync"
  else
    if [ "${rc}" -ne 0 ]; then
      echo "FAIL [${name}]: expected exit 0, got ${rc}" >&2
      echo "${output}" >&2
      exit 1
    fi
    if [ ! -f "${sync_marker}" ]; then
      echo "FAIL [${name}]: expected repo sync to be reached" >&2
      echo "${output}" >&2
      exit 1
    fi
    echo "PASS [${name}]: verified and reached repo sync"
  fi
}

run_case "untrusted-signed-tag" "2026040300-untrusted-marker" "${REPO_ROOT}" "fail"
run_case "unsigned-annotated-tag" "2026040300-unsigned" "${TRUSTED_WS}" "fail"
run_case "lightweight-tag" "2026040300-lightweight" "${TRUSTED_WS}" "fail"
run_case "head-mismatch-ahead-of-tag" "2026040300-trusted" "${TRUSTED_WS}" "fail" "refs/heads/main"
run_case "trusted-signed-tag" "2026040300-trusted" "${TRUSTED_WS}" "pass"

echo "All tag verification tests passed."
