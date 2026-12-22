# DirBackup S3cmd

[![Docker Pulls](https://img.shields.io/docker/pulls/ssedov/dirbackup-s3cmd)](https://hub.docker.com/r/ssedov/dirbackup-s3cmd)

---

Creates a compressed `tar` archive from `/data` (mounted volume or CIFS share), optionally encrypts it with [`age`](https://age-encryption.org/) public keys, uploads it to S3-compatible storage via `s3cmd`, and optionally applies GFS retention (7 daily / 4 weekly / 4 monthly).

Built on `alpine:3.23` (`s3cmd`, `age`, `tar`, `gzip`, `xz`, `cifs-utils`).

## Build and test

```shell
# Local single-arch build
make build-local TAG=dev

# Run unit + container stand tests
make test

# Multi-arch build & push (linux/amd64, linux/arm64)
make build TAG=latest
```

## Usage examples

### Backup `/data/web` to Yandex Cloud / Selectel with rotation

```shell
docker run --pull=always --rm -v /data/web:/data:ro \
  -e ROTATION=1 \
  -e BACKUP_NAME=files \
  -e S3_BUCKET=web-backup \
  -e S3_PATH=data \
  -e S3_NAME_PREFIX=srv1 \
  -e S3_ACCESS_KEY='<access_key>' \
  -e S3_SECRET_KEY='<secret_key>' \
  ssedov/dirbackup-s3cmd:latest
```

### Backup to custom S3-compatible storage (QuObjects / MinIO / Ceph) with `age` encryption

```shell
docker run --pull=always --rm -v /data/web:/data:ro \
  -e BACKUP_NAME=files \
  -e BACKUP_FORMAT=xz \
  -e S3_PROVIDER=custom \
  -e S3_ENDPOINT=https://s3.example.com \
  -e S3_REGION=us-east-1 \
  -e S3_BUCKET=app-backups \
  -e S3_PATH=web \
  -e S3_ACCESS_KEY='<access_key>' \
  -e S3_SECRET_KEY='<secret_key>' \
  -e AGE_RECIPIENTS='age1recipientone...,age1recipienttwo...' \
  -e ROTATION=1 \
  ssedov/dirbackup-s3cmd:latest
```

Decrypting and extracting a `.tar.xz.age` archive offline:

```shell
age -d -i /path/to/identity.key files_2026-03-31.tar.xz.age | tar -xJf -
```

### Backup CIFS share `\\192.168.1.254\Web-Files`

```shell
docker run --pull=always --rm --privileged \
  -e BACKUP_SRC=cifs \
  -e CIFS_HOST=192.168.1.254 \
  -e CIFS_SHARE=Web-Files \
  -e CIFS_USER=cifsuser \
  -e CIFS_PASSWORD='<cifs_password>' \
  -e BACKUP_NAME=files \
  -e S3_BUCKET=web-backup \
  -e S3_NAME_PREFIX=data \
  -e S3_ACCESS_KEY='<access_key>' \
  -e S3_SECRET_KEY='<secret_key>' \
  ssedov/dirbackup-s3cmd:latest
```

## Environment variables

- `BACKUP_DIR`: Subdirectory inside `/data` to archive (default: `""` / root of `/data`).
- `BACKUP_NAME`: Base name of the backup archive (default: `data`).
- `BACKUP_EXCLUDE`: Comma-separated exclusion patterns without spaces (e.g. `cache,*.tmp`). `*.DS_Store` is always excluded.
- `BACKUP_FORMAT`: Compression utility: `gzip` (`.tar.gz`, default) or `xz` (`.tar.xz`).
- `ADD_TIME`: When `true`, appends `_HH-MM` to the date stamp (`YYYY-MM-DD_HH-MM`). Default: `false`.
- `S3_BUCKET`: Required S3 bucket name (legacy alias `S3_BACKET` is also supported).
- `S3_ACCESS_KEY`: Required S3 access key.
- `S3_SECRET_KEY`: Required S3 secret key.
- `S3_PROVIDER`: S3 provider preset: `yandex` (default), `selectel`, or `custom`. `yandex` and `selectel` upload with `--storage-class COLD`; `custom` omits storage class and uses path-style Signature v4.
- `S3_ENDPOINT`: Required when `S3_PROVIDER=custom`. Endpoint URL or `host[:port]` (e.g. `https://s3.example.com` or `http://s3.local:9000`).
- `S3_REGION`: S3 region for `S3_PROVIDER=custom` (default: `us-east-1`).
- `S3_PATH`: Optional path prefix inside the bucket (leading/trailing slashes are normalized).
- `S3_NAME_PREFIX`: Optional filename prefix (`<prefix>_<name>_...`).
- `AGE_RECIPIENTS`: Optional comma- or whitespace-separated list of public `age1...` recipient keys. When set, the archive is encrypted before upload and uploaded with `.age` suffix. Private keys (`AGE-SECRET-KEY-...`) are rejected if present in the container environment.
- `ROTATION`: Enables GFS retention cleanup when set (e.g. `ROTATION=1`). Disabled by default.
- `ROTATION_DRY_RUN`: Logs `Will be passed:` / `Will be deleted:` without deleting objects from S3.
- `BACKUP_SRC`: Backup source type: `local` (default) or `cifs`.
- `CIFS_HOST`, `CIFS_SHARE`, `CIFS_USER`, `CIFS_PASSWORD`: Required when `BACKUP_SRC=cifs`.
- `CIFS_DOMAIN`: Optional Active Directory / SMB domain when `BACKUP_SRC=cifs`.

## Rotation Policy (7d / 4w / 4m)

Retention rules are evaluated as an independent union for the matching `<prefix><name>_*` series only (unrelated files in the same bucket/folder are never touched):

- **Daily**: all archives from the last 7 calendar days (including today).
- **Weekly**: the latest archive in each of the last 4 ISO weeks (`%G-W%V`, including current week).
- **Monthly**: the latest archive in each of the last 4 calendar months (including current month).

---

# Русский

## Описание переменных

- `BACKUP_DIR`: Подкаталог внутри `/data` для архивации, по умолчанию корень `/data`.
- `BACKUP_NAME`: Базовое имя архива, по умолчанию `data`.
- `BACKUP_EXCLUDE`: Список исключений через запятую без пробелов (например `cache,*.tmp`). `*.DS_Store` исключается всегда.
- `BACKUP_FORMAT`: Сжатие архива: `gzip` (`.tar.gz`, по умолчанию) или `xz` (`.tar.xz`).
- `ADD_TIME`: При `true` добавляет время `_HH-MM` к дате в имени файла. По умолчанию `false`.
- `S3_BUCKET`: Имя бакета S3 (обязательно; старое имя `S3_BACKET` также поддерживается для обратной совместимости).
- `S3_ACCESS_KEY`: Ключ доступа S3 (обязательно).
- `S3_SECRET_KEY`: Секретный ключ S3 (обязательно).
- `S3_PROVIDER`: Провайдер S3: `yandex` (по умолчанию), `selectel` или `custom`. Для `yandex` и `selectel` используется `--storage-class COLD`; для `custom` класс хранения не передается, включаются адресация path-style и подпись v4.
- `S3_ENDPOINT`: Адрес S3-шлюза, обязателен при `S3_PROVIDER=custom` (например `https://s3.example.com` или `http://s3.local:9000`).
- `S3_REGION`: Регион подписи для `S3_PROVIDER=custom`, по умолчанию `us-east-1`.
- `S3_PATH`: Подкаталог внутри бакета S3 (начальные и конечные `/` нормализуются).
- `S3_NAME_PREFIX`: Префикс имени файла архива, по умолчанию пусто.
- `AGE_RECIPIENTS`: Список публичных ключей получателей `age1...` (через запятую или пробел). Если задан, архив перед отправкой шифруется на все указанные ключи и получает суффикс `.age`. Передача закрытых ключей `AGE-SECRET-KEY-...` в окружение контейнера блокируется.
- `ROTATION`: Включает ротацию архивов (например `ROTATION=1`), по умолчанию выключено.
- `ROTATION_DRY_RUN`: Режим проверки ротации без удаления объектов из S3 (`Will be passed:` / `Will be deleted:`).
- `BACKUP_SRC`: Источник данных: `local` (по умолчанию) или `cifs`.
- `CIFS_HOST`, `CIFS_SHARE`, `CIFS_USER`, `CIFS_PASSWORD`: Обязательные параметры при `BACKUP_SRC=cifs`.
- `CIFS_DOMAIN`: Домен пользователя CIFS (необязательно).

## Политика ротации (7д / 4н / 4м)

Правила вычисляются независимо (объединение множеств) строго для серии `<префикс><имя>_*`, соседние файлы в бакете не затрагиваются:

- **Ежедневные**: все архивы за последние 7 календарных дней, включая текущий.
- **Еженедельные**: самый свежий архив за каждую из 4 последних ISO-недель, включая текущую.
- **Ежемесячные**: самый свежий архив за каждый из 4 последних календарных месяцев, включая текущий.
