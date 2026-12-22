#!/usr/bin/env bash
set -euo pipefail

# Smoke-test Seam 3 against an S3-compatible endpoint (e.g. QuObjects / MinIO) bucket.
# Requires S3_ENDPOINT, S3_ACCESS_KEY, and S3_SECRET_KEY in the environment.
# Optional: S3_BUCKET (default: sandbox), AGE_RECIPIENTS, AGE_IDENTITY_FILE.

[[ -n "${S3_ENDPOINT:-}" ]] || { echo "Set S3_ENDPOINT in environment" >&2; exit 1; }
[[ -n "${S3_ACCESS_KEY:-}" ]] || { echo "Set S3_ACCESS_KEY in environment" >&2; exit 1; }
[[ -n "${S3_SECRET_KEY:-}" ]] || { echo "Set S3_SECRET_KEY in environment" >&2; exit 1; }

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="$(awk -F'"' '/^APP_NAME=/{print $2}' "${REPO_DIR}/Makefile")"
IMG="${APP_NAME}:test-1752"
make -C "${REPO_DIR}" build-local TAG="test-1752" >/dev/null

S3_BUCKET="${S3_BUCKET:-sandbox}"
SMOKE_PATH="smoke-1752-$$"
WORK_DIR="$(mktemp -d)"

s3_quobjects() {
    docker run --rm -v "${WORK_DIR}:/work" \
        -e S3_PROVIDER="custom" \
        -e S3_ENDPOINT="${S3_ENDPOINT}" \
        -e S3_BUCKET="${S3_BUCKET}" \
        -e S3_ACCESS_KEY="${S3_ACCESS_KEY}" \
        -e S3_SECRET_KEY="${S3_SECRET_KEY}" \
        --entrypoint bash "${IMG}" -ec '
            source /s3-common.sh
            s3_backup_init
            s3cmd "$@"
        ' _ "$@"
}

cleanup() {
    local uris
    uris="$(s3_quobjects ls "s3://${S3_BUCKET}/${SMOKE_PATH}/" 2>/dev/null | awk '{print $NF}' | grep '^s3://' || true)"
    for u in ${uris}; do
        s3_quobjects del "${u}" >/dev/null 2>&1 || true
    done
    rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

if [[ -z "${AGE_RECIPIENTS:-}" ]]; then
    docker run --rm -v "${WORK_DIR}:/work" --entrypoint age-keygen "${IMG}" -o /work/ephemeral.key >/dev/null 2>&1
    AGE_IDENTITY_FILE="${WORK_DIR}/ephemeral.key"
    AGE_RECIPIENTS="$(docker run --rm -v "${WORK_DIR}:/work" --entrypoint age-keygen "${IMG}" -y /work/ephemeral.key)"
fi

mkdir -p "${WORK_DIR}/src"
PROBE_PAYLOAD="quobjects-smoke-$(date -u +%Y-%m-%dT%H:%M:%SZ)"
printf '%s\n' "${PROBE_PAYLOAD}" > "${WORK_DIR}/src/probe.txt"
TODAY_UTC="$(docker run --rm --entrypoint date "${IMG}" +%Y-%m-%d)"

echo "1. Uploading age-encrypted archive to ${S3_ENDPOINT} (s3://${S3_BUCKET}/${SMOKE_PATH}/)..."
docker run --rm -v "${WORK_DIR}/src:/src:ro" \
    -e S3_PROVIDER="custom" \
    -e S3_ENDPOINT="${S3_ENDPOINT}" \
    -e S3_BUCKET="${S3_BUCKET}" \
    -e S3_PATH="${SMOKE_PATH}" \
    -e S3_ACCESS_KEY="${S3_ACCESS_KEY}" \
    -e S3_SECRET_KEY="${S3_SECRET_KEY}" \
    -e AGE_RECIPIENTS="${AGE_RECIPIENTS}" \
    -e ROTATION="1" \
    --entrypoint bash "${IMG}" -ec '
        source /s3-common.sh
        s3_backup_init
        gzip -c /src/probe.txt > "/tmp/probe_'"${TODAY_UTC}"'.sql.gz"
        s3_backup_ship "/tmp/probe_'"${TODAY_UTC}"'.sql.gz" "probe"
    '

REMOTE_OBJ="s3://${S3_BUCKET}/${SMOKE_PATH}/probe_${TODAY_UTC}.sql.gz.age"

echo "2. Verifying object in S3..."
s3_quobjects ls "${REMOTE_OBJ}"

if [[ -n "${AGE_IDENTITY_FILE:-}" && -f "${AGE_IDENTITY_FILE}" ]]; then
    echo "3. Downloading and decrypting with age..."
    cp "${AGE_IDENTITY_FILE}" "${WORK_DIR}/decrypt.key"
    chmod 600 "${WORK_DIR}/decrypt.key"
    s3_quobjects get "${REMOTE_OBJ}" "/work/downloaded.sql.gz.age" >/dev/null
    docker run --rm -v "${WORK_DIR}:/work" --entrypoint sh "${IMG}" -ec '
        age -d -i /work/decrypt.key /work/downloaded.sql.gz.age | gunzip > /work/restored.txt
    '
    cmp -s "${WORK_DIR}/src/probe.txt" "${WORK_DIR}/restored.txt"
    echo "Decryption & archive verification OK!"
fi

echo "QuObjects sandbox smoke-test PASSED (temporary objects will be cleaned up on exit)."
