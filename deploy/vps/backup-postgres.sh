#!/usr/bin/env bash
# Backup seguro do PostgreSQL do zspeak (pg_dump custom format).
# Suporta cifragem opcional via age ou gpg, validacao via pg_restore --list,
# checksum SHA-256, permissoes 0600 e retencao configuravel.
# Nao passe senhas em linha de comando (use container docker ou .pgpass/PGPASSWORD no env).

set -euo pipefail
umask 077

BACKUP_DIR="${BACKUP_DIR:-/opt/zspeak/backups/postgres}"
POSTGRES_CONTAINER="${POSTGRES_CONTAINER:-zspeak-db}"
POSTGRES_DB="${POSTGRES_DB:-zspeak}"
POSTGRES_USER="${POSTGRES_USER:-zspeak}"
PG_DUMP_MODE="${PG_DUMP_MODE:-docker}" # docker | local
BACKUP_ENCRYPT_MODE="${BACKUP_ENCRYPT_MODE:-auto}" # auto | age | gpg | none
AGE_RECIPIENT="${AGE_RECIPIENT:-}"
GPG_RECIPIENT="${GPG_RECIPIENT:-}"
RETENTION_DAYS="${RETENTION_DAYS:-14}"
MIN_BACKUP_BYTES="${MIN_BACKUP_BYTES:-128}"
VERIFY_BACKUP="${VERIFY_BACKUP:-true}"

fail() {
  echo "[backup-postgres] ERRO: $*" >&2
  exit 1
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail "comando obrigatorio ausente: $1"
}

validate_positive_int() {
  local name="$1"
  local value="$2"
  [[ "$value" =~ ^[1-9][0-9]*$ ]] || fail "$name deve ser inteiro positivo (recebido: $value)"
}

validate_non_negative_int() {
  local name="$1"
  local value="$2"
  [[ "$value" =~ ^[0-9]+$ ]] || fail "$name deve ser inteiro >= 0 (recebido: $value)"
}

compute_sha256() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print $1}'
  else
    fail "sha256sum ou shasum nao encontrado"
  fi
}

file_size_bytes() {
  local file="$1"
  wc -c < "$file" | tr -d '[:space:]'
}

case "$BACKUP_DIR" in
  ""|"/"|"/tmp"|"/opt"|"/var")
    fail "BACKUP_DIR inseguro ou invalido: '$BACKUP_DIR'"
    ;;
esac
[[ "$BACKUP_DIR" == /* ]] || fail "BACKUP_DIR deve ser caminho absoluto: '$BACKUP_DIR'"

validate_positive_int "RETENTION_DAYS" "$RETENTION_DAYS"
validate_non_negative_int "MIN_BACKUP_BYTES" "$MIN_BACKUP_BYTES"

case "$PG_DUMP_MODE" in
  docker)
    require_cmd docker
    ;;
  local)
    require_cmd pg_dump
    if [[ "$VERIFY_BACKUP" == "true" ]]; then
      require_cmd pg_restore
    fi
    ;;
  *)
    fail "PG_DUMP_MODE invalido: '$PG_DUMP_MODE' (use docker ou local)"
    ;;
esac

case "$BACKUP_ENCRYPT_MODE" in
  auto)
    if [[ -n "$AGE_RECIPIENT" ]]; then
      encrypt_mode="age"
    elif [[ -n "$GPG_RECIPIENT" ]]; then
      encrypt_mode="gpg"
    else
      encrypt_mode="none"
    fi
    ;;
  age|gpg|none)
    encrypt_mode="$BACKUP_ENCRYPT_MODE"
    ;;
  *)
    fail "BACKUP_ENCRYPT_MODE invalido: '$BACKUP_ENCRYPT_MODE' (use auto, age, gpg ou none)"
    ;;
esac

if [[ "$encrypt_mode" == "age" ]]; then
  [[ -n "$AGE_RECIPIENT" ]] || fail "AGE_RECIPIENT obrigatorio quando BACKUP_ENCRYPT_MODE=age"
  require_cmd age
elif [[ "$encrypt_mode" == "gpg" ]]; then
  [[ -n "$GPG_RECIPIENT" ]] || fail "GPG_RECIPIENT obrigatorio quando BACKUP_ENCRYPT_MODE=gpg"
  require_cmd gpg
elif [[ "$encrypt_mode" == "none" ]]; then
  echo "[backup-postgres] AVISO: backup sem cifragem (defina AGE_RECIPIENT ou GPG_RECIPIENT para cifrar)." >&2
fi

mkdir -p "$BACKUP_DIR"
chmod 0700 "$BACKUP_DIR"

timestamp="$(date -u +%Y%m%dT%H%M%SZ)"
tmp_dir="$(mktemp -d "${BACKUP_DIR}/.tmp.${timestamp}.XXXXXX")"
chmod 0700 "$tmp_dir"

cleanup() {
  if [[ -n "${tmp_dir:-}" && "$tmp_dir" == "${BACKUP_DIR}/.tmp."* && -d "$tmp_dir" ]]; then
    rm -f "${tmp_dir}"/* 2>/dev/null || true
    rmdir "$tmp_dir" 2>/dev/null || true
  fi
}
trap cleanup EXIT

tmp_dump="${tmp_dir}/zspeak-${timestamp}.dump"

if [[ "$PG_DUMP_MODE" == "docker" ]]; then
  docker exec -i "$POSTGRES_CONTAINER" \
    pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" --format=custom --no-owner --no-acl \
    > "$tmp_dump"
else
  pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" --format=custom --no-owner --no-acl \
    > "$tmp_dump"
fi
chmod 0600 "$tmp_dump"

raw_size="$(file_size_bytes "$tmp_dump")"
(( raw_size >= MIN_BACKUP_BYTES )) || fail "dump muito pequeno (${raw_size} bytes < ${MIN_BACKUP_BYTES})"

if [[ "$VERIFY_BACKUP" == "true" ]]; then
  if [[ "$PG_DUMP_MODE" == "docker" ]]; then
    docker exec -i "$POSTGRES_CONTAINER" pg_restore --list < "$tmp_dump" >/dev/null
  else
    pg_restore --list "$tmp_dump" >/dev/null
  fi
fi

artifact_name="zspeak-${timestamp}.dump"
artifact_tmp="$tmp_dump"

if [[ "$encrypt_mode" == "age" ]]; then
  artifact_name="${artifact_name}.age"
  artifact_tmp="${tmp_dir}/${artifact_name}"
  age -r "$AGE_RECIPIENT" -o "$artifact_tmp" "$tmp_dump"
  chmod 0600 "$artifact_tmp"
  rm -f "$tmp_dump"
elif [[ "$encrypt_mode" == "gpg" ]]; then
  artifact_name="${artifact_name}.gpg"
  artifact_tmp="${tmp_dir}/${artifact_name}"
  gpg --batch --yes --trust-model always --encrypt \
    --recipient "$GPG_RECIPIENT" \
    --output "$artifact_tmp" \
    "$tmp_dump"
  chmod 0600 "$artifact_tmp"
  rm -f "$tmp_dump"
fi

final_size="$(file_size_bytes "$artifact_tmp")"
(( final_size >= MIN_BACKUP_BYTES )) || fail "artefato final muito pequeno (${final_size} bytes < ${MIN_BACKUP_BYTES})"

checksum="$(compute_sha256 "$artifact_tmp")"
checksum_tmp="${tmp_dir}/${artifact_name}.sha256"
printf '%s  %s\n' "$checksum" "$artifact_name" > "$checksum_tmp"
chmod 0600 "$checksum_tmp"

final_path="${BACKUP_DIR}/${artifact_name}"
final_checksum_path="${final_path}.sha256"

mv "$artifact_tmp" "$final_path"
mv "$checksum_tmp" "$final_checksum_path"
chmod 0600 "$final_path" "$final_checksum_path"

deleted_count=0
while IFS= read -r -d '' old_file; do
  rm -f "$old_file"
  deleted_count=$((deleted_count + 1))
done < <(
  find "$BACKUP_DIR" -maxdepth 1 -type f \
    \( -name 'zspeak-*.dump' -o -name 'zspeak-*.dump.age' -o -name 'zspeak-*.dump.gpg' -o -name 'zspeak-*.sha256' \) \
    -mtime +"$RETENTION_DAYS" -print0
)

echo "[backup-postgres] OK file=${final_path} bytes=${final_size} encrypt=${encrypt_mode} pruned=${deleted_count}"
