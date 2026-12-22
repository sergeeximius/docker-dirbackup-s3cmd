#!/usr/bin/env bash
set -euo pipefail

_s3_is_truthy() {
    local val="${1:-}"
    case "${val,,}" in
        ""|0|false|no|off) return 1 ;;
        *) return 0 ;;
    esac
}

s3_backup_init() {
    local template_dir="${S3CFG_TEMPLATE_DIR:-/root}"

    if [[ -z "${S3_BUCKET:-}" ]]; then
        S3_BUCKET="${S3_BACKET:-}"
    fi
    if [[ -z "${S3_BUCKET}" ]]; then
        echo "S3_BUCKET is not defined" >&2
        exit 1
    fi
    if [[ -z "${S3_ACCESS_KEY:-}" ]]; then
        echo "S3_ACCESS_KEY is not defined" >&2
        exit 1
    fi
    if [[ -z "${S3_SECRET_KEY:-}" ]]; then
        echo "S3_SECRET_KEY is not defined" >&2
        exit 1
    fi

    S3_RESOLVED_BUCKET="${S3_BUCKET}"
    S3_RESOLVED_PROVIDER="${S3_PROVIDER:-yandex}"

    case "${S3_RESOLVED_PROVIDER}" in
        yandex|selectel)
            ;;
        custom)
            if [[ -z "${S3_ENDPOINT:-}" ]]; then
                echo "S3_ENDPOINT is not defined for S3_PROVIDER=custom" >&2
                exit 1
            fi
            ;;
        *)
            echo "S3_PROVIDER must be 'yandex', 'selectel', or 'custom' (got '${S3_RESOLVED_PROVIDER}')" >&2
            exit 1
            ;;
    esac

    local clean_path="${S3_PATH:-}"
    clean_path="${clean_path#"${clean_path%%[!\/]*}"}"
    clean_path="${clean_path%"${clean_path##*[!\/]}"}"
    if [[ -n "${clean_path}" ]]; then
        S3_RESOLVED_URI_BASE="s3://${S3_RESOLVED_BUCKET}/${clean_path}"
    else
        S3_RESOLVED_URI_BASE="s3://${S3_RESOLVED_BUCKET}"
    fi

    if [[ -n "${S3_NAME_PREFIX:-}" ]]; then
        S3_RESOLVED_PREFIX="${S3_NAME_PREFIX}_"
    else
        S3_RESOLVED_PREFIX=""
    fi

    local var_name
    while IFS= read -r var_name; do
        local val="${!var_name:-}"
        if [[ "${val^^}" == *AGE-SECRET-KEY-* ]]; then
            echo "AGE secret key detected in environment (${var_name}); only public age1... recipients are allowed" >&2
            exit 1
        fi
    done < <(compgen -e)

    S3_AGE_ARGS=()
    if [[ -n "${AGE_RECIPIENTS:-}" ]]; then
        local recipient
        while IFS= read -r recipient; do
            [[ -n "${recipient}" ]] || continue
            S3_AGE_ARGS+=(-r "${recipient}")
        done < <(printf '%s\n' "${AGE_RECIPIENTS}" | tr ',[:space:]' '\n')
        if (( ${#S3_AGE_ARGS[@]} == 0 )); then
            echo "AGE_RECIPIENTS is set but contains no recipients" >&2
            exit 1
        fi
        if ! age "${S3_AGE_ARGS[@]}" </dev/null >/dev/null; then
            echo "Invalid AGE_RECIPIENTS: failed age recipient validation" >&2
            exit 1
        fi
    fi

    local s3cfg_file="${HOME}/.s3cfg"
    (
        umask 077
        if [[ "${S3_RESOLVED_PROVIDER}" == "custom" ]]; then
            local endpoint="${S3_ENDPOINT}"
            local use_https="True"
            if [[ "${endpoint}" == https://* ]]; then
                endpoint="${endpoint#https://}"
                use_https="True"
            elif [[ "${endpoint}" == http://* ]]; then
                endpoint="${endpoint#http://}"
                use_https="False"
            fi
            endpoint="${endpoint%/}"
            if [[ -z "${endpoint}" || "${endpoint}" == */* ]]; then
                echo "Invalid S3_ENDPOINT '${S3_ENDPOINT}' (expected [http(s)://]host[:port])" >&2
                exit 1
            fi
            local region="${S3_REGION:-us-east-1}"
            cat > "${s3cfg_file}" <<EOF
[default]
bucket_location = ${region}
host_base = ${endpoint}
host_bucket = ${endpoint}
use_https = ${use_https}
signature_v2 = False
EOF
        elif [[ "${S3_RESOLVED_PROVIDER}" == "selectel" ]]; then
            cp "${template_dir}/.s3cfg_selectel" "${s3cfg_file}"
        else
            cp "${template_dir}/.s3cfg_yandex" "${s3cfg_file}"
        fi
        chmod 600 "${s3cfg_file}"
        {
            echo "access_key = ${S3_ACCESS_KEY}"
            echo "secret_key = ${S3_SECRET_KEY}"
        } >> "${s3cfg_file}"
    )
}

s3_backup_rotate() {
    local backup_name="$1"
    local ref_date="${BACKUP_NOW_DATE:-$(date +%Y-%m-%d)}"
    if [[ ! "${ref_date}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || [[ "$(date -d "${ref_date}" +%Y-%m-%d 2>/dev/null || true)" != "${ref_date}" ]]; then
        echo "Invalid BACKUP_NOW_DATE '${ref_date}' (expected YYYY-MM-DD)" >&2
        exit 1
    fi

    local ls_output=""
    local ls_rc=0
    ls_output="$(s3cmd ls "${S3_RESOLVED_URI_BASE}/")" || ls_rc=$?
    if (( ls_rc != 0 )); then
        echo "Command s3cmd ls return code ${ls_rc}. Exit" >&2
        exit "${ls_rc}"
    fi

    declare -A allowed_days=()
    declare -A allowed_weeks=()
    declare -A allowed_months=()

    local i
    for ((i = 0; i < 7; i++)); do
        allowed_days["$(date -d "${ref_date} - ${i} days" +%Y-%m-%d)"]=1
    done
    for ((i = 0; i < 4; i++)); do
        allowed_weeks["$(date -d "${ref_date} - $((i * 7)) days" +%G-W%V)"]=1
    done
    local ref_month_first="${ref_date%-*}-01"
    for ((i = 0; i < 4; i++)); do
        allowed_months["$(date -d "${ref_month_first} - ${i} months" +%Y-%m)"]=1
    done

    local series_prefix="${S3_RESOLVED_PREFIX}${backup_name}_"
    local -a matched_uris=()
    declare -A uri_date=()
    declare -A best_week_key=()
    declare -A best_week_uri=()
    declare -A best_month_key=()
    declare -A best_month_uri=()

    local line uri base rest file_date file_time is_age age_rank sort_key file_week file_month
    while IFS= read -r line; do
        line="${line%$'\r'}"
        [[ -z "${line}" ]] && continue
        [[ "${line}" =~ ^[[:space:]]*DIR[[:space:]] ]] && continue
        uri="${line##* }"
        [[ "${uri}" == s3://* && "${uri}" != */ ]] || continue

        base="${uri##*/}"
        [[ "${base}" == "${series_prefix}"* ]] || continue
        rest="${base#"${series_prefix}"}"
        if [[ ! "${rest}" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2})(_([0-9]{2}-[0-9]{2}))?\.(tar|sql)\.(gz|xz)(\.age)?$ ]]; then
            continue
        fi

        file_date="${BASH_REMATCH[1]}"
        file_time="${BASH_REMATCH[3]:-00-00}"
        is_age="${BASH_REMATCH[6]:-}"
        file_week="$(date -d "${file_date}" +%G-W%V 2>/dev/null)" || continue
        file_month="${file_date%-*}"

        age_rank="0"
        [[ -n "${is_age}" ]] && age_rank="1"
        sort_key="${file_date}_${file_time}_${age_rank}"

        matched_uris+=("${uri}")
        uri_date["${uri}"]="${file_date}"

        if [[ -n "${allowed_weeks[${file_week}]:-}" ]]; then
            if [[ -z "${best_week_key[${file_week}]:-}" || "${sort_key}" > "${best_week_key[${file_week}]}" ]]; then
                best_week_key["${file_week}"]="${sort_key}"
                best_week_uri["${file_week}"]="${uri}"
            fi
        fi

        if [[ -n "${allowed_months[${file_month}]:-}" ]]; then
            if [[ -z "${best_month_key[${file_month}]:-}" || "${sort_key}" > "${best_month_key[${file_month}]}" ]]; then
                best_month_key["${file_month}"]="${sort_key}"
                best_month_uri["${file_month}"]="${uri}"
            fi
        fi
    done <<< "${ls_output}"

    declare -A keep_uri=()
    for uri in "${matched_uris[@]}"; do
        file_date="${uri_date[${uri}]}"
        if [[ -n "${allowed_days[${file_date}]:-}" ]]; then
            keep_uri["${uri}"]=1
        fi
    done
    for uri in "${best_week_uri[@]}"; do
        keep_uri["${uri}"]=1
    done
    for uri in "${best_month_uri[@]}"; do
        keep_uri["${uri}"]=1
    done

    local dry_run=0
    if _s3_is_truthy "${ROTATION_DRY_RUN:-}"; then
        dry_run=1
    fi

    for uri in "${matched_uris[@]}"; do
        if (( dry_run == 1 )); then
            if [[ -n "${keep_uri[${uri}]:-}" ]]; then
                echo "Will be passed: ${uri}"
            else
                echo "Will be deleted: ${uri}"
            fi
        else
            if [[ -n "${keep_uri[${uri}]:-}" ]]; then
                echo "Passing: ${uri}"
            else
                echo "Deleting: ${uri}"
                local del_rc=0
                s3cmd del "${uri}" || del_rc=$?
                if (( del_rc != 0 )); then
                    echo "Command s3cmd del return code ${del_rc}. Exit" >&2
                    exit "${del_rc}"
                fi
            fi
        fi
    done
}

s3_backup_ship() {
    local archive_path="$1"
    local backup_name="$2"

    if (( ${#S3_AGE_ARGS[@]} > 0 )); then
        local encrypted_path="${archive_path}.age"
        age "${S3_AGE_ARGS[@]}" -o "${encrypted_path}" "${archive_path}"
        rm -f "${archive_path}"
        archive_path="${encrypted_path}"
    fi

    local filename
    filename="$(basename "${archive_path}")"
    local remote_uri="${S3_RESOLVED_URI_BASE}/${S3_RESOLVED_PREFIX}${filename}"

    local -a put_args=()
    if [[ "${S3_RESOLVED_PROVIDER}" != "custom" ]]; then
        put_args+=(--storage-class COLD)
    fi

    local rc=0
    s3cmd "${put_args[@]}" put "${archive_path}" "${remote_uri}" || rc=$?
    rm -f "${archive_path}"
    if (( rc != 0 )); then
        echo "Command s3cmd return code ${rc}. Exit" >&2
        exit "${rc}"
    fi

    if _s3_is_truthy "${ROTATION:-}"; then
        s3_backup_rotate "${backup_name}"
    fi
}
