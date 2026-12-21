#!/usr/bin/env bash
# Backup seguro do PostgreSQL do zspeak (pg_dump custom format).
# Suporta cifragem opcional via age ou gpg (sem --trust-model always cego),
# modo --dry-run, validacao via pg_restore --list, checksum SHA-256,
# permissoes 0600 e retencao configuravel.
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
BACKUP_GPG_FINGERPRINT="${BACKUP_GPG_FINGERPRINT:-}"
BACKUP_GPG_KEYRING_FILE="${BACKUP_GPG_KEYRING_FILE:-}"
RETENTION_DAYS="${RETENTION_DAYS:-14}"
MIN_BACKUP_BYTES="${MIN_BACKUP_BYTES:-128}"
VERIFY_BACKUP="${VERIFY_BACKUP:-true}"
DRY_RUN="${DRY_RUN:-false}"

fail() {
  echo "[backup-postgres] ERRO: $*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Uso: backup-postgres.sh [--dry-run] [--help]

Valida e executa backup seguro do PostgreSQL do zspeak (pg_dump custom format).
Opcoes:
  --dry-run   Valida configuracao, ferramentas e chave GPG/age sem gravar dump nem aplicar retencao.
  --help, -h  Exibe esta ajuda.
EOF
}

while (( $# > 0 )); do
  case "$1" in
    --dry-run)
      DRY_RUN="true"
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      fail "argumento invalido: '$1' (use --help)"
      ;;
  esac
done

case "$DRY_RUN" in
  true|false) ;;
  *) fail "DRY_RUN invalido: '$DRY_RUN' (use true ou false)" ;;
esac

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

cleanup_gpg_dir() {
  local dir="$1"
  [[ -n "$dir" && -d "$dir" ]] || return 0
  # GPG 2.x cria subdiretorios/sockets (public-keys.d, private-keys-v1.d).
  find "$dir" -depth \( -type f -o -type l -o -type p -o -type s \) -delete 2>/dev/null || true
  find "$dir" -depth -type d -empty -delete 2>/dev/null || true
}

cleanup() {
  if [[ -n "${gpg_work_dir:-}" && -d "$gpg_work_dir" ]]; then
    case "$gpg_work_dir" in
      /tmp/zbkp.*|"${BACKUP_DIR}/.tmp."*|*/zspeak-backup-dryrun.*)
        cleanup_gpg_dir "$gpg_work_dir"
        ;;
    esac
  fi
  if [[ -n "${tmp_dir:-}" && "$tmp_dir" == "${BACKUP_DIR}/.tmp."* && -d "$tmp_dir" ]]; then
    rm -f "${tmp_dir}"/* 2>/dev/null || true
    rmdir "$tmp_dir" 2>/dev/null || true
  fi
}
trap cleanup EXIT

prepare_gpg_context() {
  local selector="$1"
  local expected_fpr="$2"
  local keyring_file="$3"
  local work_base="$4"

  local source_home=""
  if [[ -n "$keyring_file" ]]; then
    [[ -f "$keyring_file" && -r "$keyring_file" ]] || fail "BACKUP_GPG_KEYRING_FILE ilegivel: '$keyring_file'"
    source_home="${work_base}/gpg-import"
    mkdir -p "$source_home"
    chmod 0700 "$source_home"
    local import_err=""
    if ! import_err="$(GNUPGHOME="$source_home" gpg --batch --no-tty --quiet --import "$keyring_file" 2>&1)"; then
      fail "falha ao importar BACKUP_GPG_KEYRING_FILE: '$keyring_file' (${import_err})"
    fi
  fi

  local colon_out=""
  if [[ -n "$source_home" ]]; then
    colon_out="$(GNUPGHOME="$source_home" gpg --batch --with-colons --fingerprint --list-keys -- "$selector" 2>/dev/null)" \
      || fail "chave publica GPG nao encontrada para '$selector' em BACKUP_GPG_KEYRING_FILE"
  else
    colon_out="$(gpg --batch --with-colons --fingerprint --list-keys -- "$selector" 2>/dev/null)" \
      || fail "chave publica GPG nao encontrada para '$selector'"
  fi

  local parsed=""
  parsed="$(printf '%s\n' "$colon_out" | awk -F: '
    $1 == "pub" { in_pub = 1; trust = $2; next }
    $1 == "sub" { in_pub = 0; next }
    $1 == "fpr" && in_pub { print toupper($10) ":" trust; in_pub = 0 }
  ')"

  local count=0
  count="$(printf '%s\n' "$parsed" | awk 'NF { c++ } END { print c + 0 }')"
  (( count == 1 )) || fail "seletor GPG '$selector' deve resolver exatamente 1 chave publica (encontradas: ${count})"

  local resolved_fpr="${parsed%%:*}"
  local resolved_trust="${parsed#*:}"
  [[ "$resolved_fpr" =~ ^([0-9A-F]{40}|[0-9A-F]{64})$ ]] \
    || fail "fingerprint GPG invalido retornado para '$selector': '$resolved_fpr'"

  if [[ -n "$expected_fpr" && "$resolved_fpr" != "$expected_fpr" ]]; then
    fail "fingerprint GPG divergente (esperado: ${expected_fpr}, encontrado: ${resolved_fpr})"
  fi

  gpg_resolved_fpr="$resolved_fpr"
  gpg_encrypt_home=""

  if [[ -n "$expected_fpr" ]]; then
    # Fixa confianca apenas no fingerprint validado, dentro de keyring isolado,
    # sem mutar ~/.gnupg e sem usar --trust-model always.
    gpg_encrypt_home="${work_base}/gpg-encrypt"
    mkdir -p "$gpg_encrypt_home"
    chmod 0700 "$gpg_encrypt_home"

    local pubkey_tmp="${work_base}/verified-recipient.gpg"
    if [[ -n "$source_home" ]]; then
      GNUPGHOME="$source_home" gpg --batch --export -- "$resolved_fpr" > "$pubkey_tmp"
    else
      gpg --batch --export -- "$resolved_fpr" > "$pubkey_tmp"
    fi
    chmod 0600 "$pubkey_tmp"
    [[ -s "$pubkey_tmp" ]] || fail "falha ao exportar chave publica GPG validada: ${resolved_fpr}"

    GNUPGHOME="$gpg_encrypt_home" gpg --batch --quiet --import "$pubkey_tmp" >/dev/null 2>&1 \
      || fail "falha ao preparar keyring isolado GPG para ${resolved_fpr}"
    printf '%s:6:\n' "$resolved_fpr" | GNUPGHOME="$gpg_encrypt_home" gpg --batch --quiet --import-ownertrust >/dev/null 2>&1 \
      || fail "falha ao fixar ownertrust no keyring isolado GPG"
    rm -f "$pubkey_tmp"
    gpg_trust_mode="pinned-fpr"
  else
    case "$resolved_trust" in
      u|f)
        if [[ -n "$source_home" ]]; then
          gpg_encrypt_home="$source_home"
        fi
        gpg_trust_mode="keyring-pgp"
        ;;
      *)
        fail "chave GPG ${resolved_fpr} nao e confiavel no keyring (trust='${resolved_trust}'). Defina BACKUP_GPG_FINGERPRINT=${resolved_fpr}, assine/confie a chave no keyring ou use age."
        ;;
    esac
  fi
}

case "$BACKUP_DIR" in
  ""|"/"|"/tmp"|"/opt"|"/var")
    fail "BACKUP_DIR inseguro ou invalido: '$BACKUP_DIR'"
    ;;
esac
[[ "$BACKUP_DIR" == /* ]] || fail "BACKUP_DIR deve ser caminho absoluto: '$BACKUP_DIR'"

validate_positive_int "RETENTION_DAYS" "$RETENTION_DAYS"
validate_non_negative_int "MIN_BACKUP_BYTES" "$MIN_BACKUP_BYTES"

case "$VERIFY_BACKUP" in
  true|false) ;;
  *) fail "VERIFY_BACKUP invalido: '$VERIFY_BACKUP' (use true ou false)" ;;
esac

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

normalized_gpg_fpr=""
if [[ -n "$BACKUP_GPG_FINGERPRINT" ]]; then
  normalized_gpg_fpr="$(printf '%s' "$BACKUP_GPG_FINGERPRINT" | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')"
  [[ "$normalized_gpg_fpr" =~ ^([0-9A-F]{40}|[0-9A-F]{64})$ ]] \
    || fail "BACKUP_GPG_FINGERPRINT invalido: informe 40 ou 64 caracteres hexadecimais"
fi

case "$BACKUP_ENCRYPT_MODE" in
  auto)
    if [[ -n "$AGE_RECIPIENT" ]]; then
      encrypt_mode="age"
    elif [[ -n "$GPG_RECIPIENT" || -n "$normalized_gpg_fpr" ]]; then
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

gpg_selector=""
gpg_resolved_fpr=""
gpg_encrypt_home=""
gpg_trust_mode=""
gpg_work_dir=""

if [[ "$encrypt_mode" == "age" ]]; then
  [[ -n "$AGE_RECIPIENT" ]] || fail "AGE_RECIPIENT obrigatorio quando BACKUP_ENCRYPT_MODE=age"
  require_cmd age
elif [[ "$encrypt_mode" == "gpg" ]]; then
  gpg_selector="${GPG_RECIPIENT:-$normalized_gpg_fpr}"
  [[ -n "$gpg_selector" ]] || fail "GPG_RECIPIENT ou BACKUP_GPG_FINGERPRINT obrigatorio quando BACKUP_ENCRYPT_MODE=gpg"
  require_cmd gpg
elif [[ "$encrypt_mode" == "none" ]]; then
  echo "[backup-postgres] AVISO: backup sem cifragem (defina AGE_RECIPIENT ou GPG_RECIPIENT/BACKUP_GPG_FINGERPRINT para cifrar)." >&2
fi

if [[ "$DRY_RUN" == "true" ]]; then
  if [[ "$encrypt_mode" == "gpg" ]]; then
    # Caminho curto em /tmp evita estourar o limite de 104 bytes de socket IPC do gpg-agent no macOS/Linux.
    gpg_work_dir="$(mktemp -d /tmp/zbkp.XXXXXX)"
    chmod 0700 "$gpg_work_dir"
    prepare_gpg_context "$gpg_selector" "$normalized_gpg_fpr" "$BACKUP_GPG_KEYRING_FILE" "$gpg_work_dir"
    echo "[backup-postgres] DRY-RUN OK mode=${PG_DUMP_MODE} dir=${BACKUP_DIR} encrypt=${encrypt_mode} gpg_fpr=${gpg_resolved_fpr} gpg_trust=${gpg_trust_mode} retention_days=${RETENTION_DAYS} verify=${VERIFY_BACKUP}"
  else
    echo "[backup-postgres] DRY-RUN OK mode=${PG_DUMP_MODE} dir=${BACKUP_DIR} encrypt=${encrypt_mode} retention_days=${RETENTION_DAYS} verify=${VERIFY_BACKUP}"
  fi
  exit 0
fi

mkdir -p "$BACKUP_DIR"
chmod 0700 "$BACKUP_DIR"

timestamp="$(date -u +%Y%m%dT%H%M%SZ)"
tmp_dir="$(mktemp -d "${BACKUP_DIR}/.tmp.${timestamp}.XXXXXX")"
chmod 0700 "$tmp_dir"

if [[ "$encrypt_mode" == "gpg" ]]; then
  gpg_work_dir="$(mktemp -d /tmp/zbkp.XXXXXX)"
  chmod 0700 "$gpg_work_dir"
  prepare_gpg_context "$gpg_selector" "$normalized_gpg_fpr" "$BACKUP_GPG_KEYRING_FILE" "$gpg_work_dir"
fi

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
  if [[ -n "$gpg_encrypt_home" ]]; then
    GNUPGHOME="$gpg_encrypt_home" gpg --batch --yes --no-tty --trust-model pgp --encrypt \
      --recipient "$gpg_resolved_fpr" \
      --output "$artifact_tmp" \
      "$tmp_dump"
  else
    gpg --batch --yes --no-tty --trust-model pgp --encrypt \
      --recipient "$gpg_resolved_fpr" \
      --output "$artifact_tmp" \
      "$tmp_dump"
  fi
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
