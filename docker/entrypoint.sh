#!/usr/bin/env bash
set -euo pipefail

if [[ "$*" == "bash" ]]; then
    exec "$@"
fi

# shellcheck disable=SC1091
source /s3-common.sh

backup_src="${BACKUP_SRC:-local}"
case "${backup_src}" in
    local)
        ;;
    cifs)
        [[ -n "${CIFS_HOST:-}" ]] || { echo "CIFS_HOST is not defined" >&2; exit 1; }
        [[ -n "${CIFS_SHARE:-}" ]] || { echo "CIFS_SHARE is not defined" >&2; exit 1; }
        [[ -n "${CIFS_USER:-}" ]] || { echo "CIFS_USER is not defined" >&2; exit 1; }
        [[ -n "${CIFS_PASSWORD:-}" ]] || { echo "CIFS_PASSWORD is not defined" >&2; exit 1; }
        ;;
    *)
        echo "BACKUP_SRC can be set to 'local' or 'cifs' to determine the backup source type" >&2
        exit 1
        ;;
esac

backup_name="${BACKUP_NAME:-data}"
backup_format="${BACKUP_FORMAT:-gzip}"
case "${backup_format}" in
    gzip)
        backup_bin="gzip"
        backup_ext=".gz"
        ;;
    xz)
        backup_bin="xz"
        backup_ext=".xz"
        ;;
    *)
        echo "BACKUP_FORMAT must be 'gzip' or 'xz'" >&2
        exit 1
        ;;
esac

exclude_params=("--exclude=*.DS_Store")
if [[ -n "${BACKUP_EXCLUDE:-}" ]]; then
    if [[ "${BACKUP_EXCLUDE}" =~ ^[a-zA-Z0-9,_.\*-]+$ ]]; then
        IFS=',' read -r -a dirs <<< "${BACKUP_EXCLUDE}"
        exclude_params=()
        for dir in "${dirs[@]}"; do
            exclude_params+=("--exclude=${dir}")
        done
        exclude_params+=("--exclude=*.DS_Store")
        echo "Use tar options: ${exclude_params[*]}"
    else
        echo "BACKUP_EXCLUDE contains invalid characters, example 'ansible,.terraform,*.sql' without spaces" >&2
        exit 1
    fi
fi

s3_backup_init

if [[ "${backup_src}" == "cifs" ]]; then
    smb_creds="${HOME}/.smb-credentials"
    (
        umask 077
        {
            echo "username=${CIFS_USER}"
            echo "password=${CIFS_PASSWORD}"
            [[ -z "${CIFS_DOMAIN:-}" ]] || echo "domain=${CIFS_DOMAIN}"
        } > "${smb_creds}"
    )
    mkdir -p /data
    echo "Mount CIFS share //${CIFS_HOST}/${CIFS_SHARE}"
    mount.cifs -o "credentials=${smb_creds},iocharset=utf8" "//${CIFS_HOST}/${CIFS_SHARE}" /data
    rm -f "${smb_creds}"
fi

clean_backup_dir="${BACKUP_DIR:-}"
clean_backup_dir="${clean_backup_dir#"${clean_backup_dir%%[!\/]*}"}"
clean_backup_dir="${clean_backup_dir%"${clean_backup_dir##*[!\/]}"}"
if [[ -n "${clean_backup_dir}" ]]; then
    target_rel="data/${clean_backup_dir}"
else
    target_rel="data"
fi

if [[ "${ADD_TIME:-false}" == "true" ]]; then
    postfix="$(date +%Y-%m-%d_%H-%M).tar"
else
    postfix="$(date +%Y-%m-%d).tar"
fi

archive_tar="/tmp/${backup_name}_${postfix}"
trap 'rm -f "${archive_tar}" "${archive_tar}${backup_ext}" "${archive_tar}${backup_ext}.age"' EXIT

tar --no-xattrs "${exclude_params[@]}" -C / -cf "${archive_tar}" "${target_rel}"
"${backup_bin}" "${archive_tar}"

s3_backup_ship "${archive_tar}${backup_ext}" "${backup_name}"

if (( $# > 0 )); then
    exec "$@"
fi
