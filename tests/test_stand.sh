#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT_DIR="$(cd "${REPO_DIR}/.." && pwd)"
APP_NAME="ssedov/dirbackup-s3cmd"
IMG="${APP_NAME}:test-1752"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

assert_eq() {
    local actual="$1"
    local expected="$2"
    local msg="$3"
    if [[ "${actual}" != "${expected}" ]]; then
        fail "${msg}: expected '${expected}', got '${actual}'"
    fi
}

echo "=== [1/4] Building image via Makefile and checking OCI metadata ==="
make -C "${REPO_DIR}" build-local TAG="test-1752" >/dev/null

rel="$(docker run --rm --entrypoint cat "${IMG}" /etc/alpine-release)"
[[ "${rel}" == 3.23.* ]] || fail "${IMG} alpine-release expected 3.23.*, got ${rel}"
docker run --rm --entrypoint sh "${IMG}" -ec 's3cmd --version >/dev/null && age --version >/dev/null && date -d "2026-03-31 - 1 days" +%G-W%V >/dev/null'

lbl_title="$(docker image inspect -f '{{ index .Config.Labels "org.opencontainers.image.title" }}' "${IMG}")"
lbl_source="$(docker image inspect -f '{{ index .Config.Labels "org.opencontainers.image.source" }}' "${IMG}")"
lbl_created="$(docker image inspect -f '{{ index .Config.Labels "org.opencontainers.image.created" }}' "${IMG}")"
lbl_revision="$(docker image inspect -f '{{ index .Config.Labels "org.opencontainers.image.revision" }}' "${IMG}")"
assert_eq "${lbl_title}" "${APP_NAME}" "OCI title label"
assert_eq "${lbl_source}" "https://github.com/sergeeximius/docker-dirbackup-s3cmd" "OCI source label"
[[ "${lbl_created}" =~ ^20[0-9]{2}-[0-9]{2}-[0-9]{2}T ]] || fail "OCI created label invalid: '${lbl_created}'"
[[ "${lbl_revision}" =~ ^[0-9a-f]{7,}$ ]] || fail "OCI revision label invalid: '${lbl_revision}'"

for peer in "${ROOT_DIR}/docker-mysqldump-s3cmd" "${ROOT_DIR}/docker-pgdump-s3cmd"; do
    if [[ -d "${peer}" ]]; then
        for shared in .dockerignore .gitignore docker/s3-common.sh docker/.s3cfg_yandex docker/.s3cfg_selectel tests/test_s3_common.sh tests/test_quobjects_sandbox.sh; do
            cmp -s "${REPO_DIR}/${shared}" "${peer}/${shared}" || fail "${shared} differs in ${peer}"
        done
    fi
done

RUN_ID="dir1752-$$"
NET_NAME="net-${RUN_ID}"
S3_CTR="s3-${RUN_ID}"
TMP_HOST="$(mktemp -d)"

cleanup() {
    docker rm -f "${S3_CTR}" >/dev/null 2>&1 || true
    docker network rm "${NET_NAME}" >/dev/null 2>&1 || true
    rm -rf "${TMP_HOST}"
}
trap cleanup EXIT

echo "=== [2/4] Starting isolated S3 stand ==="
docker network create "${NET_NAME}" >/dev/null

S3_AK="stand-access-key"
S3_SK="stand-secret-key"
S3_BUCKET="stand-bucket"
cat > "${TMP_HOST}/s3.json" <<EOF
{
  "identities": [
    {
      "name": "stand",
      "credentials": [
        {
          "accessKey": "${S3_AK}",
          "secretKey": "${S3_SK}"
        }
      ],
      "actions": ["Admin", "Read", "List", "Tagging", "Write"]
    }
  ]
}
EOF

docker run -d --name "${S3_CTR}" --network "${NET_NAME}" --network-alias s3 \
    -v "${TMP_HOST}/s3.json:/etc/seaweedfs/s3.json:ro" \
    chrislusf/seaweedfs:latest \
    server -dir=/tmp -s3 -s3.port=8333 -s3.region=us-east-1 -s3.config=/etc/seaweedfs/s3.json >/dev/null

cat > "${TMP_HOST}/s3cfg" <<EOF
[default]
host_base = s3:8333
host_bucket = s3:8333
bucket_location = us-east-1
use_https = False
signature_v2 = False
access_key = ${S3_AK}
secret_key = ${S3_SK}
EOF

s3_helper() {
    docker run --rm --network "${NET_NAME}" \
        -v "${TMP_HOST}:/work" \
        --entrypoint s3cmd "${IMG}" -c /work/s3cfg "$@"
}

for _ in $(seq 1 40); do
    if s3_helper ls >/dev/null 2>&1; then break; fi
    sleep 1
done
s3_helper mb "s3://${S3_BUCKET}" >/dev/null

docker run --rm -v "${TMP_HOST}:/work" --entrypoint age-keygen "${IMG}" -o /work/age1.key >/dev/null 2>&1
docker run --rm -v "${TMP_HOST}:/work" --entrypoint age-keygen "${IMG}" -o /work/age2.key >/dev/null 2>&1
PUB1="$(docker run --rm -v "${TMP_HOST}:/work" --entrypoint age-keygen "${IMG}" -y /work/age1.key)"
PUB2="$(docker run --rm -v "${TMP_HOST}:/work" --entrypoint age-keygen "${IMG}" -y /work/age2.key)"

echo "=== [3/4] Testing dirbackup-s3cmd (parity with 2.2 + xz + age) ==="
mkdir -p "${TMP_HOST}/src/sub" "${TMP_HOST}/legacy_dir_out" "${TMP_HOST}/new_dir_out" "${TMP_HOST}/xz_age_out"
printf 'hello-utf8-привет\n' > "${TMP_HOST}/src/sub/readme.txt"
printf 'ignore-me' > "${TMP_HOST}/src/.DS_Store"
printf 'skip-tmp' > "${TMP_HOST}/src/skip.tmp"

docker run --rm -v "${TMP_HOST}/src:/data:ro" -v "${TMP_HOST}/legacy_dir_out:/out" \
    --entrypoint bash ssedov/dirbackup-s3cmd:2.2 -ec '
        tar --no-xattrs --exclude="*.tmp" --exclude="*.DS_Store" -cf /out/files.tar data
        gzip /out/files.tar
    '

docker run --rm --network "${NET_NAME}" -v "${TMP_HOST}/src:/data:ro" \
    -e BACKUP_NAME="files" \
    -e BACKUP_EXCLUDE="*.tmp" \
    -e S3_PROVIDER="custom" \
    -e S3_ENDPOINT="http://s3:8333" \
    -e S3_BUCKET="${S3_BUCKET}" \
    -e S3_PATH="/dirtest/" \
    -e S3_NAME_PREFIX="srv1" \
    -e S3_ACCESS_KEY="${S3_AK}" \
    -e S3_SECRET_KEY="${S3_SK}" \
    "${IMG}" >/dev/null

TODAY_UTC="$(docker run --rm --entrypoint date "${IMG}" +%Y-%m-%d)"
s3_helper get "s3://${S3_BUCKET}/dirtest/srv1_files_${TODAY_UTC}.tar.gz" "/work/new_dir_out/files.tar.gz" >/dev/null

tar -tzf "${TMP_HOST}/legacy_dir_out/files.tar.gz" | sort > "${TMP_HOST}/legacy_list.txt"
tar -tzf "${TMP_HOST}/new_dir_out/files.tar.gz" | sort > "${TMP_HOST}/new_list.txt"
assert_eq "$(cat "${TMP_HOST}/new_list.txt")" "$(cat "${TMP_HOST}/legacy_list.txt")" "dirbackup 2.2 vs new tar entry list"

docker run --rm --network "${NET_NAME}" -v "${TMP_HOST}/src:/data:ro" \
    -e BACKUP_NAME="filesxz" \
    -e BACKUP_EXCLUDE="*.tmp" \
    -e BACKUP_FORMAT="xz" \
    -e S3_PROVIDER="custom" \
    -e S3_ENDPOINT="http://s3:8333" \
    -e S3_BUCKET="${S3_BUCKET}" \
    -e S3_PATH="dirtest" \
    -e S3_ACCESS_KEY="${S3_AK}" \
    -e S3_SECRET_KEY="${S3_SK}" \
    -e AGE_RECIPIENTS="${PUB1},${PUB2}" \
    "${IMG}" >/dev/null

s3_helper get "s3://${S3_BUCKET}/dirtest/filesxz_${TODAY_UTC}.tar.xz.age" "/work/xz_age_out/archive.tar.xz.age" >/dev/null
docker run --rm -v "${TMP_HOST}:/work" --entrypoint sh "${IMG}" -ec '
    age -d -i /work/age2.key /work/xz_age_out/archive.tar.xz.age | tar -xJf - -C /work/xz_age_out
'
assert_eq "$(cat "${TMP_HOST}/xz_age_out/data/sub/readme.txt")" "hello-utf8-привет" "dirbackup xz+age decrypted content"

echo "=== [4/4] Testing live S3 GFS rotation (ROTATION_DRY_RUN + ROTATION) ==="
printf 'seed' > "${TMP_HOST}/seed.bin"
for obj in \
    "files_2026-03-30.tar.gz.age" \
    "files_2026-03-25.tar.gz.age" \
    "files_2026-03-24.tar.gz.age" \
    "files_2026-03-20.tar.gz.age" \
    "files_2026-03-18.tar.gz.age" \
    "files_2026-02-28.tar.gz.age" \
    "files_2026-02-15.tar.gz.age" \
    "files_2025-11-30.tar.gz" \
    "neighbor_2025-01-01.tar.gz"; do
    s3_helper put /work/seed.bin "s3://${S3_BUCKET}/rot/${obj}" >/dev/null
done

docker run --rm --network "${NET_NAME}" -v "${TMP_HOST}/src:/data:ro" \
    -e BACKUP_NAME="files" \
    -e S3_PROVIDER="custom" -e S3_ENDPOINT="http://s3:8333" \
    -e S3_BUCKET="${S3_BUCKET}" -e S3_PATH="rot" \
    -e S3_ACCESS_KEY="${S3_AK}" -e S3_SECRET_KEY="${S3_SK}" \
    -e AGE_RECIPIENTS="${PUB1}" \
    -e ROTATION="1" -e ROTATION_DRY_RUN="1" -e BACKUP_NOW_DATE="${TODAY_UTC}" \
    "${IMG}" >/dev/null

count_after_dry="$(s3_helper ls "s3://${S3_BUCKET}/rot/" | wc -l | tr -d ' ')"
assert_eq "${count_after_dry}" "10" "dry-run leaves all 9 seeded + 1 new objects intact"

s3_helper del "s3://${S3_BUCKET}/rot/files_${TODAY_UTC}.tar.gz.age" >/dev/null 2>&1 || true
s3_helper put /work/seed.bin "s3://${S3_BUCKET}/rot/files_2026-03-31.tar.gz.age" >/dev/null

docker run --rm --network "${NET_NAME}" \
    -e S3_PROVIDER="custom" -e S3_ENDPOINT="http://s3:8333" \
    -e S3_BUCKET="${S3_BUCKET}" -e S3_PATH="rot" \
    -e S3_ACCESS_KEY="${S3_AK}" -e S3_SECRET_KEY="${S3_SK}" \
    -e ROTATION="1" -e BACKUP_NOW_DATE="2026-03-31" \
    --entrypoint bash "${IMG}" -ec 'source /s3-common.sh && s3_backup_init && s3_backup_rotate files' >/dev/null

remaining="$(s3_helper ls "s3://${S3_BUCKET}/rot/" | awk '{print $NF}' | sed 's#.*/##' | sort)"
expected_remaining="$(cat <<'EOF' | sort
files_2026-03-31.tar.gz.age
files_2026-03-30.tar.gz.age
files_2026-03-25.tar.gz.age
files_2026-03-20.tar.gz.age
files_2026-02-28.tar.gz.age
neighbor_2025-01-01.tar.gz
EOF
)"
assert_eq "${remaining}" "${expected_remaining}" "live S3 rotation kept exact expected objects"

echo "ALL STAND TESTS PASSED!"
