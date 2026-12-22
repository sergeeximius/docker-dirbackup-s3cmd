#!/usr/bin/env bash
# shellcheck disable=SC2030,SC2031
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMMON_SH="${REPO_ROOT}/docker/s3-common.sh"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

assert_eq() {
    local actual="$1"
    local expected="$2"
    local msg="${3:-values match}"
    if [[ "$actual" != "$expected" ]]; then
        fail "${msg}: expected '${expected}', got '${actual}'"
    fi
}

assert_contains() {
    local haystack="$1"
    local needle="$2"
    local msg="${3:-contains ${needle}}"
    if [[ "$haystack" != *"$needle"* ]]; then
        fail "${msg}: did not find '${needle}' in '${haystack}'"
    fi
}

setup_sandbox() {
    SANDBOX="$(mktemp -d)"
    export HOME="${SANDBOX}/home"
    mkdir -p "${HOME}" "${SANDBOX}/bin" "${SANDBOX}/root" "${SANDBOX}/work"
    cp "${REPO_ROOT}/docker/.s3cfg_yandex" "${SANDBOX}/root/.s3cfg_yandex"
    cp "${REPO_ROOT}/docker/.s3cfg_selectel" "${SANDBOX}/root/.s3cfg_selectel"
    export S3CFG_TEMPLATE_DIR="${SANDBOX}/root"
    export S3CMD_LOG="${SANDBOX}/s3cmd.log"
    export PATH="${SANDBOX}/bin:${PATH}"

    cat >"${SANDBOX}/bin/s3cmd" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "${S3CMD_LOG}"
if [[ -n "${MOCK_S3CMD_RC:-}" && "${MOCK_S3CMD_RC}" != "0" ]]; then
    exit "${MOCK_S3CMD_RC}"
fi
for ((idx = 1; idx <= $#; idx++)); do
    if [[ "${!idx}" == "put" ]]; then
        src_idx=$((idx + 1))
        cp "${!src_idx}" "${SANDBOX_UPLOADED_FILE}"
        break
    fi
done
if [[ "${1:-}" == "ls" && -n "${MOCK_S3CMD_LS_FILE:-}" && -f "${MOCK_S3CMD_LS_FILE}" ]]; then
    cat "${MOCK_S3CMD_LS_FILE}"
fi
exit 0
EOF
    export SANDBOX_UPLOADED_FILE="${SANDBOX}/uploaded_object"
    chmod +x "${SANDBOX}/bin/s3cmd"
}

# Slice 1: Default yandex provider, S3_BACKET/S3_BUCKET, COLD class, and S3_PATH slash normalization
test_slice1_yandex_and_paths() {
    setup_sandbox
    # Subcase A: legacy S3_BACKET + empty S3_PATH -> no double slash, yandex COLD
    (
        unset S3_BUCKET S3_PROVIDER S3_PATH S3_NAME_PREFIX AGE_RECIPIENTS ROTATION
        export S3_BACKET="legacy-bucket"
        export S3_ACCESS_KEY="test-ak"
        export S3_SECRET_KEY="test-sk"
        # shellcheck disable=SC1090
        source "${COMMON_SH}"
        s3_backup_init
        echo "sql-data" > "${SANDBOX}/work/mydb_2026-12-22.sql.gz"
        s3_backup_ship "${SANDBOX}/work/mydb_2026-12-22.sql.gz" "mydb"
    )
    local perms
    perms="$(stat -c '%a' "${HOME}/.s3cfg")"
    assert_eq "${perms}" "600" ".s3cfg permissions"
    local cfg
    cfg="$(cat "${HOME}/.s3cfg")"
    assert_contains "${cfg}" "host_base = storage.yandexcloud.net" "yandex host_base"
    assert_contains "${cfg}" "host_bucket = %(bucket)s.storage.yandexcloud.net" "yandex host_bucket"
    assert_contains "${cfg}" "access_key = test-ak" "access_key written"
    assert_contains "${cfg}" "secret_key = test-sk" "secret_key written"

    local cmd_log
    cmd_log="$(cat "${S3CMD_LOG}")"
    assert_eq "${cmd_log}" "--storage-class COLD put ${SANDBOX}/work/mydb_2026-12-22.sql.gz s3://legacy-bucket/mydb_2026-12-22.sql.gz" "s3cmd args without S3_PATH"
    rm -rf "${SANDBOX}"

    # Subcase B: S3_BUCKET overrides S3_BACKET, S3_PATH trims leading/trailing slashes, S3_NAME_PREFIX applied
    setup_sandbox
    (
        export S3_BUCKET="new-bucket"
        export S3_BACKET="ignored-bucket"
        export S3_ACCESS_KEY="test-ak"
        export S3_SECRET_KEY="test-sk"
        export S3_PATH="/nested/folder/"
        export S3_NAME_PREFIX="prod"
        # shellcheck disable=SC1090
        source "${COMMON_SH}"
        s3_backup_init
        echo "sql-data" > "${SANDBOX}/work/mydb_2026-12-22.sql.gz"
        s3_backup_ship "${SANDBOX}/work/mydb_2026-12-22.sql.gz" "mydb"
    )
    cmd_log="$(cat "${S3CMD_LOG}")"
    assert_eq "${cmd_log}" "--storage-class COLD put ${SANDBOX}/work/mydb_2026-12-22.sql.gz s3://new-bucket/nested/folder/prod_mydb_2026-12-22.sql.gz" "s3cmd args with normalized S3_PATH and prefix"
    rm -rf "${SANDBOX}"
    echo "PASS: test_slice1_yandex_and_paths"
}

# Slice 2: selectel & custom providers (QuObjects https / local http, path-style, v4, no COLD) + s3cmd exit code
test_slice2_providers_and_exit_code() {
    # Subcase A: selectel keeps COLD and uses selectel template
    setup_sandbox
    (
        export S3_BUCKET="sel-bucket"
        export S3_ACCESS_KEY="sel-ak"
        export S3_SECRET_KEY="sel-sk"
        export S3_PROVIDER="selectel"
        # shellcheck disable=SC1090
        source "${COMMON_SH}"
        s3_backup_init
        echo "data" > "${SANDBOX}/work/files_2026-12-22.tar.gz"
        s3_backup_ship "${SANDBOX}/work/files_2026-12-22.tar.gz" "files"
    )
    local cfg cmd_log
    cfg="$(cat "${HOME}/.s3cfg")"
    assert_contains "${cfg}" "host_base = s3.storage.selcloud.ru" "selectel host_base"
    cmd_log="$(cat "${S3CMD_LOG}")"
    assert_eq "${cmd_log}" "--storage-class COLD put ${SANDBOX}/work/files_2026-12-22.tar.gz s3://sel-bucket/files_2026-12-22.tar.gz" "selectel keeps COLD"
    rm -rf "${SANDBOX}"

    # Subcase B: custom provider for S3-compatible gateway (https://s3.example.com, default us-east-1, path-style, v4, NO COLD)
    setup_sandbox
    (
        export S3_BUCKET="app-backups"
        export S3_ACCESS_KEY="svc-app"
        export S3_SECRET_KEY="svc-secret"
        export S3_PROVIDER="custom"
        export S3_ENDPOINT="https://s3.example.com/"
        unset S3_REGION
        # shellcheck disable=SC1090
        source "${COMMON_SH}"
        s3_backup_init
        echo "data" > "${SANDBOX}/work/appdb_2026-12-22.sql.gz"
        s3_backup_ship "${SANDBOX}/work/appdb_2026-12-22.sql.gz" "appdb"
    )
    cfg="$(cat "${HOME}/.s3cfg")"
    assert_contains "${cfg}" "host_base = s3.example.com" "custom https host_base"
    assert_contains "${cfg}" "host_bucket = s3.example.com" "custom path-style host_bucket"
    assert_contains "${cfg}" "bucket_location = us-east-1" "custom default S3_REGION"
    assert_contains "${cfg}" "use_https = True" "custom use_https True"
    assert_contains "${cfg}" "signature_v2 = False" "custom signature v4"
    cmd_log="$(cat "${S3CMD_LOG}")"
    assert_eq "${cmd_log}" "put ${SANDBOX}/work/appdb_2026-12-22.sql.gz s3://app-backups/appdb_2026-12-22.sql.gz" "custom omits COLD storage class"
    rm -rf "${SANDBOX}"

    # Subcase C: custom provider with http:// endpoint and explicit S3_REGION
    setup_sandbox
    (
        export S3_BUCKET="stand"
        export S3_ACCESS_KEY="minio"
        export S3_SECRET_KEY="minio123"
        export S3_PROVIDER="custom"
        export S3_ENDPOINT="http://minio:9000"
        export S3_REGION="ru-1"
        # shellcheck disable=SC1090
        source "${COMMON_SH}"
        s3_backup_init
    )
    cfg="$(cat "${HOME}/.s3cfg")"
    assert_contains "${cfg}" "host_base = minio:9000" "custom http host_base with port"
    assert_contains "${cfg}" "host_bucket = minio:9000" "custom http host_bucket with port"
    assert_contains "${cfg}" "bucket_location = ru-1" "custom explicit S3_REGION"
    assert_contains "${cfg}" "use_https = False" "custom use_https False for http://"
    rm -rf "${SANDBOX}"

    # Subcase D: custom without S3_ENDPOINT fails, unknown S3_PROVIDER fails, and non-zero s3cmd exit code is preserved & reported
    setup_sandbox
    local rc=0 out=""
    out="$(
        export S3_BUCKET="b" S3_ACCESS_KEY="a" S3_SECRET_KEY="s" S3_PROVIDER="custom"
        unset S3_ENDPOINT
        # shellcheck disable=SC1090
        source "${COMMON_SH}"
        s3_backup_init 2>&1
    )" || rc=$?
    assert_eq "${rc}" "1" "missing S3_ENDPOINT exits 1"
    assert_contains "${out}" "S3_ENDPOINT is not defined" "missing S3_ENDPOINT message"

    rc=0
    out="$(
        export S3_BUCKET="b" S3_ACCESS_KEY="a" S3_SECRET_KEY="s" S3_PROVIDER="typo"
        # shellcheck disable=SC1090
        source "${COMMON_SH}"
        s3_backup_init 2>&1
    )" || rc=$?
    assert_eq "${rc}" "1" "invalid S3_PROVIDER exits 1"

    rc=0
    out="$(
        export S3_BUCKET="b" S3_ACCESS_KEY="a" S3_SECRET_KEY="s" MOCK_S3CMD_RC="12"
        # shellcheck disable=SC1090
        source "${COMMON_SH}"
        s3_backup_init
        echo "x" > "${SANDBOX}/work/db_2026-12-22.sql.gz"
        s3_backup_ship "${SANDBOX}/work/db_2026-12-22.sql.gz" "db" 2>&1
    )" || rc=$?
    assert_eq "${rc}" "12" "s3cmd non-zero exit code preserved"
    assert_contains "${out}" "return code 12" "s3cmd error message reports actual exit code 12"
    rm -rf "${SANDBOX}"
    echo "PASS: test_slice2_providers_and_exit_code"
}

# Slice 3: age encryption on multiple AGE_RECIPIENTS, .age suffix, decryption by any recipient, and secret key rejection
test_slice3_age_encryption() {
    setup_sandbox
    local key1="${SANDBOX}/k1.txt"
    local key2="${SANDBOX}/k2.txt"
    age-keygen -o "${key1}" >/dev/null 2>&1
    age-keygen -o "${key2}" >/dev/null 2>&1
    local pub1 pub2
    pub1="$(age-keygen -y "${key1}")"
    pub2="$(age-keygen -y "${key2}")"

    local payload="Sample SQL dump payload 12345"
    printf '%s' "${payload}" > "${SANDBOX}/work/appdb_2026-12-22.sql.gz"

    (
        export S3_BUCKET="app-backups"
        export S3_ACCESS_KEY="svc-app"
        export S3_SECRET_KEY="svc-secret"
        export S3_PROVIDER="custom"
        export S3_ENDPOINT="https://s3.example.com"
        export AGE_RECIPIENTS="${pub1}, ${pub2}"
        # shellcheck disable=SC1090
        source "${COMMON_SH}"
        s3_backup_init
        s3_backup_ship "${SANDBOX}/work/appdb_2026-12-22.sql.gz" "appdb"
    )

    local cmd_log
    cmd_log="$(cat "${S3CMD_LOG}")"
    assert_eq "${cmd_log}" "put ${SANDBOX}/work/appdb_2026-12-22.sql.gz.age s3://app-backups/appdb_2026-12-22.sql.gz.age" "uploaded .age object"
    if [[ -e "${SANDBOX}/work/appdb_2026-12-22.sql.gz" ]]; then
        fail "plaintext archive must not remain on disk after encryption"
    fi

    local dec1 dec2
    dec1="$(age -d -i "${key1}" "${SANDBOX_UPLOADED_FILE}")"
    dec2="$(age -d -i "${key2}" "${SANDBOX_UPLOADED_FILE}")"
    assert_eq "${dec1}" "${payload}" "recipient 1 decrypts archive"
    assert_eq "${dec2}" "${payload}" "recipient 2 decrypts archive"

    # Reject AGE-SECRET-KEY anywhere in AGE_RECIPIENTS or environment
    local secret_line
    secret_line="$(grep '^AGE-SECRET-KEY-' "${key1}")"
    local rc=0
    (
        export S3_BUCKET="b" S3_ACCESS_KEY="a" S3_SECRET_KEY="s" AGE_RECIPIENTS="${secret_line}"
        # shellcheck disable=SC1090
        source "${COMMON_SH}"
        s3_backup_init >/dev/null 2>&1
    ) || rc=$?
    assert_eq "${rc}" "1" "secret key in AGE_RECIPIENTS rejected"

    rc=0
    (
        export S3_BUCKET="b" S3_ACCESS_KEY="a" S3_SECRET_KEY="s" AGE_RECIPIENTS="${pub1}" LEAKED_VAR="${secret_line}"
        # shellcheck disable=SC1090
        source "${COMMON_SH}"
        s3_backup_init >/dev/null 2>&1
    ) || rc=$?
    assert_eq "${rc}" "1" "secret key in any env var rejected"

    rc=0
    (
        export S3_BUCKET="b" S3_ACCESS_KEY="a" S3_SECRET_KEY="s" AGE_RECIPIENTS="invalid-recipient"
        # shellcheck disable=SC1090
        source "${COMMON_SH}"
        s3_backup_init >/dev/null 2>&1
    ) || rc=$?
    assert_eq "${rc}" "1" "malformed recipient rejected"

    rc=0
    (
        export S3_BUCKET="b" S3_ACCESS_KEY="a" S3_SECRET_KEY="s" AGE_RECIPIENTS=" , "
        # shellcheck disable=SC1090
        source "${COMMON_SH}"
        s3_backup_init >/dev/null 2>&1
    ) || rc=$?
    assert_eq "${rc}" "1" "whitespace/comma-only AGE_RECIPIENTS rejected"

    rc=0
    (
        mkdir -p "${SANDBOX}/globdir"
        touch "${SANDBOX}/globdir/${pub1}"
        cd "${SANDBOX}/globdir"
        export S3_BUCKET="b" S3_ACCESS_KEY="a" S3_SECRET_KEY="s" AGE_RECIPIENTS="*"
        # shellcheck disable=SC1090
        source "${COMMON_SH}"
        s3_backup_init >/dev/null 2>&1
    ) || rc=$?
    assert_eq "${rc}" "1" "AGE_RECIPIENTS must not glob-expand filenames"

    rm -rf "${SANDBOX}"
    echo "PASS: test_slice3_age_encryption"
}

# Slice 4: GFS rotation (7d / 4w / 4m), month-end & cross-year edge cases, series isolation, dry-run
test_slice4_rotation_gfs() {
    # Subcase A: 2026-03-31 (31st day of month, intraday dumps, mixed .age + legacy, neighbor series untouched)
    setup_sandbox
    export MOCK_S3CMD_LS_FILE="${SANDBOX}/ls_out.txt"
    cat > "${MOCK_S3CMD_LS_FILE}" <<'EOF'
                          DIR  s3://app-backups/sub/subfolder/
2026-03-31 03:00       1024  s3://app-backups/sub/prod_app.db_2026-03-31.sql.gz.age
2026-03-30 15:00       1024  s3://app-backups/sub/prod_app.db_2026-03-30_15-00.sql.gz.age
2026-03-30 03:00       1024  s3://app-backups/sub/prod_app.db_2026-03-30_03-00.sql.gz.age
2026-03-25 03:00       1024  s3://app-backups/sub/prod_app.db_2026-03-25.sql.gz.age
2026-03-24 03:00       1024  s3://app-backups/sub/prod_app.db_2026-03-24.sql.gz.age
2026-03-20 14:00       1024  s3://app-backups/sub/prod_app.db_2026-03-20_14-00.sql.gz.age
2026-03-20 02:00       1024  s3://app-backups/sub/prod_app.db_2026-03-20_02-00.sql.gz.age
2026-03-14 03:00       1024  s3://app-backups/sub/prod_app.db_2026-03-14.sql.gz.age
2026-03-10 03:00       1024  s3://app-backups/sub/prod_app.db_2026-03-10.sql.gz.age
2026-03-05 03:00       1024  s3://app-backups/sub/prod_app.db_2026-03-05.sql.gz.age
2026-02-28 03:00       1024  s3://app-backups/sub/prod_app.db_2026-02-28.sql.gz.age
2026-02-15 03:00       1024  s3://app-backups/sub/prod_app.db_2026-02-15.sql.gz.age
2026-01-31 03:00       1024  s3://app-backups/sub/prod_app.db_2026-01-31.sql.gz
2026-01-10 03:00       1024  s3://app-backups/sub/prod_app.db_2026-01-10.sql.gz
2025-12-30 03:00       1024  s3://app-backups/sub/prod_app.db_2025-12-30.sql.gz
2025-12-01 03:00       1024  s3://app-backups/sub/prod_app.db_2025-12-01.sql.gz
2025-11-30 03:00       1024  s3://app-backups/sub/prod_app.db_2025-11-30.sql.gz
2025-01-01 03:00       1024  s3://app-backups/sub/prod_app.db_extra_2025-01-01.sql.gz
2025-01-01 03:00       1024  s3://app-backups/sub/prod_app_db_2025-01-01.sql.gz
2025-01-01 03:00       1024  s3://app-backups/sub/notes.txt
EOF

    printf 'sql' > "${SANDBOX}/work/app.db_2026-03-31.sql.gz"
    (
        export S3_BUCKET="app-backups"
        export S3_PATH="sub"
        export S3_NAME_PREFIX="prod"
        export S3_ACCESS_KEY="ak"
        export S3_SECRET_KEY="sk"
        export S3_PROVIDER="custom"
        export S3_ENDPOINT="https://s3.example.com"
        export ROTATION="1"
        export BACKUP_NOW_DATE="2026-03-31"
        # shellcheck disable=SC1090
        source "${COMMON_SH}"
        s3_backup_init
        s3_backup_ship "${SANDBOX}/work/app.db_2026-03-31.sql.gz" "app.db" >/dev/null
    )

    local del_lines expected_dels
    del_lines="$({ grep '^del ' "${S3CMD_LOG}" || true; } | sort)"
    expected_dels="$(cat <<'EOF' | sort
del s3://app-backups/sub/prod_app.db_2026-03-24.sql.gz.age
del s3://app-backups/sub/prod_app.db_2026-03-20_02-00.sql.gz.age
del s3://app-backups/sub/prod_app.db_2026-03-10.sql.gz.age
del s3://app-backups/sub/prod_app.db_2026-03-05.sql.gz.age
del s3://app-backups/sub/prod_app.db_2026-02-15.sql.gz.age
del s3://app-backups/sub/prod_app.db_2026-01-10.sql.gz
del s3://app-backups/sub/prod_app.db_2025-12-01.sql.gz
del s3://app-backups/sub/prod_app.db_2025-11-30.sql.gz
EOF
)"
    assert_eq "${del_lines}" "${expected_dels}" "GFS 7d/4w/4m exact deletion set on 2026-03-31"
    rm -rf "${SANDBOX}"

    # Subcase B: Month-end / week collision (2026-02-28 Sat & 2026-03-01 Sun are both in 2026-W09)
    # On 2026-03-08: 2026-03-01 is outside 7-day window (Mar 02..Mar 08), wins W09 weekly,
    # while 2026-02-28 MUST ALSO survive as February monthly!
    setup_sandbox
    export MOCK_S3CMD_LS_FILE="${SANDBOX}/ls_out.txt"
    cat > "${MOCK_S3CMD_LS_FILE}" <<'EOF'
2026-03-08 03:00       1024  s3://b/files_2026-03-08.tar.xz
2026-03-01 03:00       1024  s3://b/files_2026-03-01.tar.xz
2026-02-28 03:00       1024  s3://b/files_2026-02-28.tar.xz
2026-02-25 03:00       1024  s3://b/files_2026-02-25.tar.xz
EOF
    printf 'tar' > "${SANDBOX}/work/files_2026-03-08.tar.xz"
    (
        export S3_BUCKET="b" S3_ACCESS_KEY="a" S3_SECRET_KEY="s"
        export ROTATION="1" BACKUP_NOW_DATE="2026-03-08"
        # shellcheck disable=SC1090
        source "${COMMON_SH}"
        s3_backup_init
        s3_backup_ship "${SANDBOX}/work/files_2026-03-08.tar.xz" "files" >/dev/null
    )
    del_lines="$(grep '^del ' "${S3CMD_LOG}" || true)"
    assert_eq "${del_lines}" "del s3://b/files_2026-02-25.tar.xz" "both 2026-03-01 (weekly W09) and 2026-02-28 (monthly Feb) preserved"
    rm -rf "${SANDBOX}"

    # Subcase C: Cross-year ISO week (2026-01-02 Fri is 2026-W01; 2025-12-29 Mon is also 2026-W01;
    # on 2026-01-10 Sat [2026-W02], 2026-01-03 wins 2026-W01 while 2025-12-29 wins monthly 2025-12, and 2025-12-28 wins 2025-W52!)
    setup_sandbox
    export MOCK_S3CMD_LS_FILE="${SANDBOX}/ls_out.txt"
    cat > "${MOCK_S3CMD_LS_FILE}" <<'EOF'
2026-01-10 03:00       1024  s3://b/files_2026-01-10.tar.gz
2026-01-03 03:00       1024  s3://b/files_2026-01-03.tar.gz
2025-12-29 03:00       1024  s3://b/files_2025-12-29.tar.gz
2025-12-28 03:00       1024  s3://b/files_2025-12-28.tar.gz
2025-12-22 03:00       1024  s3://b/files_2025-12-22.tar.gz
EOF
    printf 'tar' > "${SANDBOX}/work/files_2026-01-10.tar.gz"
    local dry_out
    dry_out="$(
        export S3_BUCKET="b" S3_ACCESS_KEY="a" S3_SECRET_KEY="s"
        export ROTATION="1" ROTATION_DRY_RUN="1" BACKUP_NOW_DATE="2026-01-10"
        # shellcheck disable=SC1090
        source "${COMMON_SH}"
        s3_backup_init
        s3_backup_ship "${SANDBOX}/work/files_2026-01-10.tar.gz" "files"
    )"
    del_lines="$(grep '^del ' "${S3CMD_LOG}" || true)"
    assert_eq "${del_lines}" "" "ROTATION_DRY_RUN performs zero s3cmd del calls"
    assert_contains "${dry_out}" "Will be deleted: s3://b/files_2025-12-22.tar.gz" "dry-run marks older W52 duplicate for deletion"
    assert_contains "${dry_out}" "Will be passed: s3://b/files_2025-12-28.tar.gz" "dry-run keeps 2025-12-28 as latest of 2025-W52"
    assert_contains "${dry_out}" "Will be passed: s3://b/files_2025-12-29.tar.gz" "dry-run keeps 2025-12-29 as latest of 2025-12"

    local bad_date_rc=0
    (
        export S3_BUCKET="b" S3_ACCESS_KEY="a" S3_SECRET_KEY="s"
        export ROTATION="1" BACKUP_NOW_DATE="not-a-date"
        # shellcheck disable=SC1090
        source "${COMMON_SH}"
        s3_backup_init
        s3_backup_rotate "files" >/dev/null 2>&1
    ) || bad_date_rc=$?
    assert_eq "${bad_date_rc}" "1" "invalid BACKUP_NOW_DATE rejected"
    rm -rf "${SANDBOX}"

    echo "PASS: test_slice4_rotation_gfs"
}

test_slice1_yandex_and_paths
test_slice2_providers_and_exit_code
test_slice3_age_encryption
test_slice4_rotation_gfs
