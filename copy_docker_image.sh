#!/usr/bin/env bash
set +x
set -euo pipefail

#scp -i ~/id_rsa ~/test_scripts_keystack/copy_docker_image.sh ebochkov-installer-v2-lcm-01.vm.lab.itkey.com:/home/kolla/

#sudo chown kolla copy_docker_image.sh

#bash copy_docker_image.sh \
#  --lcm-config /home/kolla/installer/lcm-k0s/lcm-config.yaml \
#  --source repo.itkey.com/project_k \
#  --tags 'adminui-frontend:comp-ks2026.2.3-rc1.1-66b2fc0f-sberlinux'

usage() {
  cat <<'HELP'
Использование:
  copy-docker-image.sh --source HOST/PROJECT --target HOST/PROJECT \
    --tags 'image:tag image:another-tag other-image:tag'
  copy-docker-image.sh --lcm-config PATH --source HOST/PROJECT \
    --tags 'image:tag'

Параметры и переменные окружения:
  --source, -s, --s   SOURCE      Откуда копировать. HTTPS, без конечного /.
  --target, -t, --t   TARGET      Куда копировать. HTTPS, без конечного /.
  --tags              TAGS        Список image:tag через пробел, одним аргументом.
  --lcm-config        LCM_CONFIG  Путь к lcm-config.yaml.
  --help, -h                      Показать справку.

Учётные данные:
  SOURCE_USER, SOURCE_PASSWORD    Чтение из исходного реестра.
  TARGET_USER, TARGET_PASSWORD    Запись в целевой реестр.
  SOURCE_CA, TARGET_CA            Необязательные пути к PEM-файлам CA.

Аргументы имеют приоритет над окружением. Из LCM_CONFIG берётся docker_fqdn,
если TARGET не задан, с сохранением пути проекта из SOURCE. Для этого хоста
пользователь по умолчанию admin. При отсутствии TARGET_PASSWORD для admin
скрипт пытается прочитать lcm-nexus/nexus-admin-password из текущего Kubernetes.
Если TARGET_CA не задан, для этого хоста читается публичный CA из cert-manager.
Если TARGET_CA остаётся пустым, запросы к назначению выполняются с curl -k и предупреждением.
Недостающие логин и пароль источника запрашиваются через терминал.
С LCM_CONFIG учётные данные назначения определяются автоматически.
Без LCM_CONFIG недостающие данные назначения запрашиваются через терминал.
Ввод пароля скрыт.

Существующий тег с тем же digest пропускается. При другом digest выполнение
останавливается. Нужны bash, curl, jq, awk, sha256sum и mktemp. Для LCM_CONFIG
также нужен yq, для чтения Kubernetes Secret — kubectl и base64.
HELP
}

die() { printf '%s\n' "$*" >&2; exit 1; }

source_origin=SOURCE
target_origin=TARGET
while (( $# )); do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --source|-s|--s|--target|-t|--t|--tags|--lcm-config)
      (( $# >= 2 )) && [[ -n "$2" && "$2" != --* ]] || die "Нужно значение для $1"
      case "$1" in
        --source|-s|--s) SOURCE=$2; source_origin=--source ;;
        --target|-t|--t) TARGET=$2; target_origin=--target ;;
        --tags) TAGS=$2 ;;
        --lcm-config) LCM_CONFIG=$2 ;;
      esac
      shift 2 ;;
    *) die "Неизвестный аргумент: $1. См. --help." ;;
  esac
done

umask 077
source_prefix=${SOURCE:-}
target_prefix=${TARGET:-}
source_prefix=${source_prefix#https://}
target_prefix=${target_prefix#https://}
source_prefix=${source_prefix%/}
target_prefix=${target_prefix%/}
prefix_pattern='^[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]+)?(/[a-z0-9][a-z0-9._-]*)*$'
[[ "$source_prefix" =~ $prefix_pattern ]] || die 'Задай SOURCE или --source в формате host/project.'
read -r -a images <<< "${TAGS:-}"
(( ${#images[@]} )) || die 'Задай TAGS или --tags.'
for image in "${images[@]}"; do
  [[ "$image" =~ ^[a-z0-9][a-z0-9._-]*(/[a-z0-9][a-z0-9._-]*)*:[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] ||
    die "Ожидается имя образа и тег: $image"
done

lcm_host=''
if [[ -n "${LCM_CONFIG:-}" ]]; then
  command -v yq >/dev/null || die 'Для LCM_CONFIG нужен yq.'
  lcm_host=$(yq '.docker_fqdn' "$LCM_CONFIG")
  [[ "$lcm_host" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]+)?$ && "$lcm_host" != null ]] ||
    die 'В LCM_CONFIG не задан корректный docker_fqdn.'
  if [[ -z "$target_prefix" ]]; then
    target_prefix="$lcm_host${source_prefix#"${source_prefix%%/*}"}"
    target_origin="docker_fqdn из LCM-конфига, путь проекта из источника"
  fi
fi
[[ "$target_prefix" =~ $prefix_pattern ]] || die 'Задай TARGET, --target или LCM_CONFIG.'
for cmd in curl jq awk sha256sum mktemp; do
  command -v "$cmd" >/dev/null || die "Не найдена команда $cmd."
done

source_host=${source_prefix%%/*}
target_host=${target_prefix%%/*}
source_user_info='не задан'
source_password_info='не задан'
target_user_info='не задан'
target_password_info='не задан'
lcm_secret_error=''
[[ -z "${SOURCE_USER:-}" ]] || source_user_info="$SOURCE_USER [SOURCE_USER]"
[[ -z "${SOURCE_PASSWORD:-}" ]] || source_password_info='<скрыто> [SOURCE_PASSWORD]'
[[ -z "${TARGET_USER:-}" ]] || target_user_info="$TARGET_USER [TARGET_USER]"
[[ -z "${TARGET_PASSWORD:-}" ]] || target_password_info='<скрыто> [TARGET_PASSWORD]'

if [[ -n "$lcm_host" && "$target_host" == "$lcm_host" ]]; then
  if [[ -z "${TARGET_USER:-}" ]]; then
    TARGET_USER=admin
    target_user_info='admin [LCM]'
  fi
  if [[ "$TARGET_USER" == admin && -z "${TARGET_PASSWORD:-}" ]]; then
    if ! command -v kubectl >/dev/null || ! command -v base64 >/dev/null; then
      lcm_secret_error='Для чтения пароля Nexus нужны kubectl и base64.'
    elif ! encoded_password=$(kubectl get secret nexus-admin-password -n lcm-nexus \
      -o 'jsonpath={.data.password}'); then
      lcm_secret_error='kubectl не смог прочитать Secret lcm-nexus/nexus-admin-password. Причина указана выше.'
    elif [[ -z "$encoded_password" ]]; then
      lcm_secret_error='В Secret lcm-nexus/nexus-admin-password поле password отсутствует или пустое.'
    elif ! TARGET_PASSWORD=$(printf '%s' "$encoded_password" | base64 --decode) ||
      [[ -z "$TARGET_PASSWORD" ]]; then
      lcm_secret_error='Не удалось декодировать поле password в Secret lcm-nexus/nexus-admin-password.'
    else
      TARGET_PASSWORD=${TARGET_PASSWORD//$'\r'/}
      target_password_info='<скрыто> [Kubernetes Secret lcm-nexus/nexus-admin-password]'
    fi
    unset encoded_password
  fi
fi

printf 'Копирование образов через Registry API\n\n'
if [[ -n "${LCM_CONFIG:-}" ]]; then
  printf 'LCM-конфиг   %s\n' "$LCM_CONFIG"
else
  printf 'Режим        ручной\n'
fi
printf 'Источник     %s [%s]\n' "$source_prefix" "$source_origin"
printf 'Назначение   %s [%s]\n' "$target_prefix" "$target_origin"
printf '\nОбразы\n'
printf '  %s\n' "${images[@]}"
printf '\nДоступ к источнику %s (чтение)\n  Логин       %s\n  Пароль      %s\n' \
  "$source_host" "$source_user_info" "$source_password_info"
printf '\nДоступ к назначению %s (запись)\n  Логин       %s\n  Пароль      %s\n\n' \
  "$target_host" "$target_user_info" "$target_password_info"

ask() {
  local name=$1 label=$2 value
  [[ -z "${!name:-}" ]] || return 0
  if [[ "$name" == *_PASSWORD ]]; then
    read -r -s -p "$label: " value </dev/tty || die "Задай $name в окружении."
    printf '\n' >&2
  else
    read -r -p "$label: " value </dev/tty || die "Задай $name в окружении."
  fi
  [[ -n "$value" ]] || die "Пустое значение $name."
  printf -v "$name" '%s' "$value"
}

if [[ -n "${LCM_CONFIG:-}" ]]; then
  [[ -z "$lcm_secret_error" ]] || die "Ошибка: $lcm_secret_error"
  missing=()
  for name in TARGET_USER TARGET_PASSWORD; do
    [[ -n "${!name:-}" ]] || missing+=("$name")
  done
  (( ${#missing[@]} == 0 )) || die "Ошибка: задайте переменные ${missing[*]}."
fi

ask SOURCE_USER "Логин для чтения из $source_host"
ask SOURCE_PASSWORD "Пароль для чтения из $source_host"
if [[ -z "${LCM_CONFIG:-}" ]]; then
  ask TARGET_USER "Логин для записи в $target_host"
  ask TARGET_PASSWORD "Пароль для записи в $target_host"
fi

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
target_insecure=false

if [[ -z "${TARGET_CA:-}" && -n "$lcm_host" && "$target_host" == "$lcm_host" ]]; then
  ca_secret=root-secret
  ca_field='tls\.crt'
  if [[ "$(yq '.vault_pki_enabled' "$LCM_CONFIG")" == true ]]; then
    ca_secret=vault-ca
    ca_field='ca\.pem'
  fi
  ca_file="$work/nexus-ca.pem"
  if command -v kubectl >/dev/null && command -v base64 >/dev/null &&
     kubectl -n cert-manager get secret "$ca_secret" \
       -o "jsonpath={.data.$ca_field}" | base64 --decode > "$ca_file" &&
     [[ -s "$ca_file" ]]; then
    TARGET_CA="$ca_file"
    printf 'TLS назначения: CA из cert-manager/%s\n\n' "$ca_secret"
  fi
fi

if [[ -z "${TARGET_CA:-}" ]]; then
  target_insecure=true
  printf 'Предупреждение: CA для %s недоступен. Запросы к Nexus выполняются с curl -k.\n\n' "$target_host" >&2
fi
accept='application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'

registry_curl() {
  local credentials=$1 ca=$2
  shift 2
  local -a tls=()
  [[ -z "$ca" ]] || tls=(--cacert "$ca")
  [[ "$credentials" != *$'\n'* && "$credentials" != *$'\r'* ]] ||
    die 'Учётные данные содержат перевод строки.'
  credentials=${credentials//\\/\\\\}
  credentials=${credentials//\"/\\\"}
  printf 'user = "%s"\n' "$credentials" |
    curl -q --config - --silent --show-error --connect-timeout 20 \
      --proto '=https' --proto-redir '=https' "${tls[@]}" "$@"
}
source_curl() {
  registry_curl "$SOURCE_USER:$SOURCE_PASSWORD" "${SOURCE_CA:-}" "$@" ||
    die "Ошибка запроса к источнику $source_host. Для собственного CA укажите SOURCE_CA."
}
target_curl() {
  local -a options=()
  [[ "$target_insecure" != true ]] || options=(-k)
  registry_curl "$TARGET_USER:$TARGET_PASSWORD" "${TARGET_CA:-}" "${options[@]}" "$@" ||
    die "Ошибка запроса к назначению $target_host. Для другого CA укажите TARGET_CA."
}

header() {
  awk -v key="$1:" 'tolower($1) == tolower(key) {
    sub(/\r$/, ""); sub(/^[^:]+:[[:space:]]*/, ""); value=$0
  } END { print value }' "$2"
}

file_digest() {
  local sum
  sum=$(sha256sum -- "$1")
  printf 'sha256:%s\n' "${sum%% *}"
}

copy_blob() {
  local digest=$1 status location separator='?'
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || die "Некорректный digest: $digest"
  status=$(target_curl -I -o /dev/null -w '%{http_code}' "$dst/blobs/$digest")
  case "$status" in
    200) return ;;
    404) ;;
    *) die "Nexus HEAD $digest: HTTP $status" ;;
  esac

  source_curl --fail --location -o "$work/blob" "$src/blobs/$digest"
  [[ "$(file_digest "$work/blob")" == "$digest" ]] || die "Digest blob не совпал: $digest"

  status=$(target_curl -X POST -H 'Content-Length: 0' \
    -D "$work/upload.headers" -o /dev/null -w '%{http_code}' "$dst/blobs/uploads/")
  [[ "$status" == 202 ]] || die "Nexus POST blob: HTTP $status"
  location=$(header Location "$work/upload.headers")
  case "$location" in
    "https://$target_host/"*) ;;
    //*) die 'Nexus вернул Location другого хоста.' ;;
    /*) location="https://$target_host$location" ;;
    *) die 'Nexus вернул неподдерживаемый Location.' ;;
  esac

  [[ "$location" != *\?* ]] || separator='&'
  status=$(target_curl -X PUT -H 'Content-Type: application/octet-stream' \
    --upload-file "$work/blob" -o /dev/null -w '%{http_code}' \
    "${location}${separator}digest=$digest")
  [[ "$status" == 201 ]] || die "Nexus PUT blob: HTTP $status"
  rm -f -- "$work/blob"
}

copy_manifest() {
  local ref=$1 manifest="$work/$1.json" headers="$work/$1.headers"
  local digest media_type status child blob entries actual

  source_curl --fail -H "Accept: $accept" -D "$headers" \
    -o "$manifest" "$src/manifests/$ref"
  digest=$(file_digest "$manifest")
  if [[ "$ref" == sha256:* && "$digest" != "$ref" ]]; then
    die "Digest исходного манифеста не совпал: $ref."
  fi

  status=$(target_curl -I -H "Accept: $accept" -D "$headers.target" \
    -o /dev/null -w '%{http_code}' "$dst/manifests/$ref")
  case "$status" in
    200)
      actual=$(header Docker-Content-Digest "$headers.target")
      [[ "$actual" == "$digest" ]] || die "Конфликт тега $ref. Digest источника: $digest. Digest назначения: ${actual:-не получен}."
      if [[ "$ref" == "$tag" ]]; then
        printf '  Уже существует. Digest совпадает с источником: %s\n' "$digest"
        skipped=$((skipped + 1))
      fi
      return ;;
    404) ;;
    *) die "Nexus HEAD manifest $ref: HTTP $status" ;;
  esac

  if [[ "$ref" == "$tag" ]]; then
    printf '  Перенос недостающих слоёв\n'
  fi
  media_type=$(header Content-Type "$headers")
  media_type=${media_type%%;*}
  case "$media_type" in
    application/vnd.oci.image.index.v1+json|application/vnd.docker.distribution.manifest.list.v2+json)
      entries=$(jq -er '.manifests[].digest' "$manifest")
      while IFS= read -r child; do
        [[ "$child" =~ ^sha256:[0-9a-f]{64}$ ]] || die "Некорректный digest: $child"
        copy_manifest "$child"
      done <<< "$entries" ;;
    application/vnd.oci.image.manifest.v1+json|application/vnd.docker.distribution.manifest.v2+json)
      entries=$(jq -er '.config.digest, .layers[].digest' "$manifest")
      while IFS= read -r blob; do
        copy_blob "$blob"
      done <<< "$entries" ;;
    *) die "Неподдерживаемый тип манифеста: $media_type" ;;
  esac

  if [[ "$ref" == "$tag" ]]; then
    printf '  Публикация манифеста\n'
  fi
  status=$(target_curl -X PUT -H "Content-Type: $media_type" \
    --data-binary "@$manifest" -o /dev/null -w '%{http_code}' "$dst/manifests/$ref")
  [[ "$status" == 201 ]] || die "Nexus PUT manifest $ref: HTTP $status"
  target_curl --fail -I -H "Accept: $accept" -D "$headers.target" \
    -o /dev/null "$dst/manifests/$ref"
  actual=$(header Docker-Content-Digest "$headers.target")
  [[ "$actual" == "$digest" ]] || die "Digest опубликованного $ref не совпал: $actual."
  if [[ "$ref" == "$tag" ]]; then
    printf '  Опубликован. Digest совпадает с источником: %s\n' "$digest"
    published=$((published + 1))
  fi
}

repository_path() {
  local prefix=$1 name=$2 host=${1%%/*}
  printf 'https://%s/v2%s/%s\n' "$host" "${prefix#"$host"}" "$name"
}

published=0
skipped=0
index=0
for image in "${images[@]}"; do
  index=$((index + 1))
  name=${image%:*}
  tag=${image##*:}
  src=$(repository_path "$source_prefix" "$name")
  dst=$(repository_path "$target_prefix" "$name")
  printf '[%s/%s] %s\n' "$index" "${#images[@]}" "$image"
  copy_manifest "$tag"
done
printf '\nГотово. Опубликовано: %s. Уже существовало: %s.\n' "$published" "$skipped"
