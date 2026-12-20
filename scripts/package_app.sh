#!/bin/zsh
set -euo pipefail

GENERATE_DMG=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dmg)
      GENERATE_DMG=1
      shift
      ;;
    -h|--help)
      echo "Uso: $0 [--dmg]"
      echo "  --dmg  Gera instalador DMG em build/dist/ (mantendo apenas o último DMG)"
      echo
      echo "Variáveis para o ffmpeg embutido (quando não há cache em ~/.cache/zspeak/ffmpeg-arm64/ffmpeg):"
      echo "  FFMPEG_BIN     Caminho de um binário ffmpeg pré-instalado (ex.: /opt/homebrew/bin/ffmpeg)"
      echo "  FFMPEG_URL     URL HTTPS versionada do zip do ffmpeg (sem /redirect/latest/)"
      echo "  FFMPEG_SHA256  SHA-256 (64 hex) obrigatório do zip indicado em FFMPEG_URL"
      exit 0
      ;;
    *)
      echo "Argumento inválido: $1 (use --dmg ou --help)" >&2
      exit 1
      ;;
  esac
done

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="zspeak"
DERIVED_DATA_PATH="$ROOT_DIR/build"
DIST_DIR="$DERIVED_DATA_PATH/dist"
BUILD_DIR="$DERIVED_DATA_PATH/Build/Products/Release"
APP_DIR="$ROOT_DIR/build/$APP_NAME.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
INFO_PLIST="$ROOT_DIR/zspeak/Info.plist"
ENTITLEMENTS="$ROOT_DIR/zspeak/zspeak.entitlements"
APP_RESOURCES_DIR="$ROOT_DIR/Resources"
LOCAL_SIGNING_IDENTITY_NAME="zspeak Local Code Signing"
ALLOW_MISSING_MLX_METALLIB="${ALLOW_MISSING_MLX_METALLIB:-0}"

# ffmpeg arm64 — usa cache local, FFMPEG_BIN explícito ou download HTTPS versionado com SHA-256 obrigatório
FFMPEG_URL="${FFMPEG_URL:-}"
FFMPEG_SHA256="${FFMPEG_SHA256:-}"
FFMPEG_BIN="${FFMPEG_BIN:-}"
FFMPEG_CACHE_DIR="$HOME/.cache/zspeak/ffmpeg-arm64"
FFMPEG_CACHE_BINARY="$FFMPEG_CACHE_DIR/ffmpeg"
FFMPEG_SOURCE_BINARY="$FFMPEG_CACHE_BINARY"

detect_identity() {
  security find-identity -v -p codesigning \
    | awk -F '"' '/Developer ID Application:|Apple Development:|Mac Developer:/ { print $2; exit }'
}

detect_local_identity() {
  security find-identity -v -p codesigning \
    | awk -F '"' -v name="$LOCAL_SIGNING_IDENTITY_NAME" '$0 ~ name { print $2; exit }'
}

create_local_identity() {
  local identity
  identity="$(detect_local_identity)"
  if [[ -n "$identity" ]]; then
    echo "$identity"
    return 0
  fi

  local cert_dir="$HOME/.cache/zspeak/codesign"
  local keychain="$HOME/Library/Keychains/login.keychain-db"
  local key_path="$cert_dir/zspeak-local-codesign.key"
  local cert_path="$cert_dir/zspeak-local-codesign.crt"
  local p12_path="$cert_dir/zspeak-local-codesign.p12"
  local p12_password="zspeak-local-codesign"
  local openssl_config="$cert_dir/openssl-code-signing.cnf"

  mkdir -p "$cert_dir"
  cat > "$openssl_config" <<CONFIG
[ req ]
distinguished_name = req_distinguished_name
x509_extensions = v3_req
prompt = no

[ req_distinguished_name ]
CN = $LOCAL_SIGNING_IDENTITY_NAME

[ v3_req ]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = codeSigning
subjectKeyIdentifier = hash
CONFIG

  echo "  Criando identidade local de assinatura: $LOCAL_SIGNING_IDENTITY_NAME" >&2
  openssl req \
    -new \
    -newkey rsa:2048 \
    -x509 \
    -days 3650 \
    -nodes \
    -config "$openssl_config" \
    -keyout "$key_path" \
    -out "$cert_path" >/dev/null 2>&1

  openssl pkcs12 \
    -export \
    -out "$p12_path" \
    -inkey "$key_path" \
    -in "$cert_path" \
    -passout pass:"$p12_password" >/dev/null 2>&1

  security import "$p12_path" \
    -k "$keychain" \
    -P "$p12_password" \
    -A \
    -T /usr/bin/codesign \
    -T /usr/bin/security >/dev/null

  security add-trusted-cert \
    -d \
    -r trustRoot \
    -p codeSign \
    -k "$keychain" \
    "$cert_path" >/dev/null 2>&1 || true

  identity="$(detect_local_identity)"
  if [[ -n "$identity" ]]; then
    echo "$identity"
  fi
}

# O macOS casa a permissão de Acessibilidade pelo REQUISITO DESIGNADO, que
# inclui o certificado que assinou o app. Se a identidade mudar entre builds, o
# grant existente para de valer: o toggle continua ligado nos Ajustes, mas
# AXIsProcessTrusted() passa a devolver false e a hotkey/colagem morrem em
# silêncio. Foi exatamente o que aconteceu ao alternar entre o certificado local
# e o "Apple Development".
#
# Por isso a identidade é FIXADA no primeiro uso e reaproveitada enquanto
# existir no keychain. Para trocar de propósito: SIGNING_IDENTITY="..." ./scripts/package_app.sh
# >>> bloco-identidade (extraído por scripts/tests/signing_identity_test.sh)
IDENTITY_PIN_FILE="$HOME/.cache/zspeak/codesign/pinned-identity"

pinned_identity() {
  [[ -f "$IDENTITY_PIN_FILE" ]] || return 1
  local pinned
  pinned="$(cat "$IDENTITY_PIN_FILE")"
  [[ -n "$pinned" ]] || return 1
  # Só reaproveita se o certificado ainda existir — senão a assinatura falharia.
  security find-identity -v -p codesigning | grep -qF -- "$pinned" || return 1
  echo "$pinned"
}

PREVIOUS_IDENTITY=""
if [[ -f "$IDENTITY_PIN_FILE" ]]; then
  PREVIOUS_IDENTITY="$(cat "$IDENTITY_PIN_FILE")"
fi

if [[ -n "${SIGNING_IDENTITY:-}" ]]; then
  :  # escolha explícita do usuário vence
elif SIGNING_IDENTITY="$(pinned_identity)"; then
  :  # reusa a identidade fixada
else
  SIGNING_IDENTITY="$(detect_identity)"
  if [[ -z "${SIGNING_IDENTITY}" ]]; then
    SIGNING_IDENTITY="$(create_local_identity)"
  fi
  if [[ -z "${SIGNING_IDENTITY}" ]]; then
    echo "  AVISO: identidade local indisponível; usando assinatura ad-hoc."
    SIGNING_IDENTITY="-"
  fi
fi

if [[ -n "$PREVIOUS_IDENTITY" && "$PREVIOUS_IDENTITY" != "$SIGNING_IDENTITY" ]]; then
  echo "  ATENÇÃO: a identidade de assinatura mudou."
  echo "    antes: $PREVIOUS_IDENTITY"
  echo "    agora: $SIGNING_IDENTITY"
  echo "    A permissão de Acessibilidade concedida antes NÃO vale para esta assinatura."
  echo "    Ajustes > Privacidade e Segurança > Acessibilidade: remova o zspeak no botão '-' e conceda de novo."
fi

if [[ "$SIGNING_IDENTITY" != "-" ]]; then
  mkdir -p "$(dirname "$IDENTITY_PIN_FILE")"
  printf '%s' "$SIGNING_IDENTITY" > "$IDENTITY_PIN_FILE"
fi
# <<< bloco-identidade

download_ffmpeg() {
  if [[ -n "$FFMPEG_BIN" ]]; then
    if [[ ! -f "$FFMPEG_BIN" ]] || [[ ! -x "$FFMPEG_BIN" ]]; then
      echo "  ERRO: FFMPEG_BIN inválido ou não executável: $FFMPEG_BIN" >&2
      return 1
    fi
    FFMPEG_SOURCE_BINARY="$FFMPEG_BIN"
    echo "  Usando ffmpeg pré-instalado de FFMPEG_BIN: $FFMPEG_SOURCE_BINARY"
    if ! file "$FFMPEG_SOURCE_BINARY" | grep -q "arm64"; then
      echo "  AVISO: ffmpeg em FFMPEG_BIN não é arm64 nativo — verifique."
    fi
    return 0
  fi

  if [[ -f "$FFMPEG_CACHE_BINARY" ]] && [[ -x "$FFMPEG_CACHE_BINARY" ]]; then
    FFMPEG_SOURCE_BINARY="$FFMPEG_CACHE_BINARY"
    echo "  ffmpeg cache hit ($(du -h "$FFMPEG_CACHE_BINARY" | cut -f1))"
    return 0
  fi

  if [[ -z "$FFMPEG_URL" ]] || [[ -z "$FFMPEG_SHA256" ]]; then
    echo "  ERRO: ffmpeg não está em cache e FFMPEG_URL/FFMPEG_SHA256 não foram definidos." >&2
    echo "        Defina FFMPEG_BIN=/caminho/para/ffmpeg OU informe uma URL HTTPS versionada + SHA-256:" >&2
    echo "        FFMPEG_URL=\"https://.../ffmpeg-<versao>.zip\" FFMPEG_SHA256=\"<sha256-64-hex>\" $0" >&2
    return 1
  fi

  if [[ "$FFMPEG_URL" != https://* ]] || [[ "$FFMPEG_URL" == *"/redirect/latest/"* ]]; then
    echo "  ERRO: FFMPEG_URL deve usar HTTPS e apontar para artefato versionado (não /redirect/latest/)." >&2
    return 1
  fi

  local expected_sha256="${FFMPEG_SHA256:l}"
  if [[ ! "$expected_sha256" =~ ^[0-9a-f]{64}$ ]]; then
    echo "  ERRO: FFMPEG_SHA256 inválido (esperado 64 caracteres hexadecimais)." >&2
    return 1
  fi

  mkdir -p "$FFMPEG_CACHE_DIR"
  local tmp_zip="$(mktemp -t ffmpeg-XXXXXX.zip)"

  echo "  Baixando ffmpeg arm64 de URL versionada..."
  if ! curl -fsSL --proto '=https' --tlsv1.2 -o "$tmp_zip" "$FFMPEG_URL"; then
    rm -f "$tmp_zip"
    echo "  ERRO: download do ffmpeg falhou. Verifique URL e conexão com a internet." >&2
    return 1
  fi

  if ! printf '%s  %s\n' "$expected_sha256" "$tmp_zip" | shasum -a 256 -c - >/dev/null 2>&1; then
    local actual_sha256
    actual_sha256="$(shasum -a 256 "$tmp_zip" | awk '{print $1}')"
    rm -f "$tmp_zip"
    echo "  ERRO: checksum SHA-256 do ffmpeg não confere." >&2
    echo "        esperado: $expected_sha256" >&2
    echo "        obtido:   $actual_sha256" >&2
    return 1
  fi

  local tmp_extract="$(mktemp -d)"
  if ! unzip -q "$tmp_zip" -d "$tmp_extract"; then
    rm -rf "$tmp_extract" "$tmp_zip"
    echo "  ERRO: extração do ffmpeg.zip falhou." >&2
    return 1
  fi

  # Localiza o binário ffmpeg dentro do zip (estrutura pode variar)
  local extracted_binary="$(find "$tmp_extract" -type f -name ffmpeg -perm +111 | head -n 1)"
  if [[ -z "$extracted_binary" ]]; then
    extracted_binary="$(find "$tmp_extract" -type f -name ffmpeg | head -n 1)"
  fi
  if [[ -z "$extracted_binary" ]]; then
    rm -rf "$tmp_extract" "$tmp_zip"
    echo "  ERRO: binário ffmpeg não encontrado no zip baixado." >&2
    return 1
  fi

  cp "$extracted_binary" "$FFMPEG_CACHE_BINARY"
  chmod +x "$FFMPEG_CACHE_BINARY"
  rm -rf "$tmp_extract" "$tmp_zip"
  FFMPEG_SOURCE_BINARY="$FFMPEG_CACHE_BINARY"

  # Valida que é um executável arm64
  if ! file "$FFMPEG_CACHE_BINARY" | grep -q "arm64"; then
    echo "  AVISO: ffmpeg baixado não é arm64 nativo — verifique."
  fi

  echo "  ffmpeg baixado, verificado (SHA-256) e cacheado ($(du -h "$FFMPEG_CACHE_BINARY" | cut -f1))"
}

echo "==> Buildando binário"
cd "$ROOT_DIR"
xcodebuild \
  -scheme "$APP_NAME" \
  -configuration Release \
  -destination "platform=macOS" \
  -derivedDataPath "$DERIVED_DATA_PATH" \
  build

echo "==> Preparando ffmpeg arm64 (para transcrição de arquivos não-nativos)"
download_ffmpeg

echo "==> Montando bundle em $APP_DIR"
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
cp "$BUILD_DIR/$APP_NAME" "$MACOS_DIR/$APP_NAME"
cp "$INFO_PLIST" "$CONTENTS_DIR/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleExecutable $APP_NAME" "$CONTENTS_DIR/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleName $APP_NAME" "$CONTENTS_DIR/Info.plist"

# Copia recursos próprios do app, incluindo o ícone usado pelo Dock/Finder.
if [[ -d "$APP_RESOURCES_DIR" ]]; then
  ditto "$APP_RESOURCES_DIR" "$RESOURCES_DIR"
fi

# Copia resource bundles gerados por dependências SwiftPM.
# Sem isso, componentes como KeyboardShortcuts.Recorder tentam acessar
# Bundle.module em runtime e derrubam o app instalado.
resource_bundles=( "$BUILD_DIR"/*.bundle(N) )
if (( ${#resource_bundles} > 0 )); then
  for bundle in "${resource_bundles[@]}"; do
    ditto "$bundle" "$RESOURCES_DIR/$(basename "$bundle")"
  done
  echo "  ${#resource_bundles} resource bundle(s) copiado(s) para Contents/Resources"
fi

# Copia ffmpeg para dentro do bundle
if [[ -f "$FFMPEG_SOURCE_BINARY" ]]; then
  cp "$FFMPEG_SOURCE_BINARY" "$MACOS_DIR/ffmpeg"
  chmod +x "$MACOS_DIR/ffmpeg"
  echo "  ffmpeg copiado para $MACOS_DIR/ffmpeg"
else
  echo "  AVISO: ffmpeg não disponível — feature de transcrição de arquivos não-nativos ficará indisponível"
fi

echo "==> Compilando Metal shaders do MLX"
METAL_DIR="$ROOT_DIR/build/SourcePackages/checkouts/mlx-swift/Source/Cmlx/mlx-generated/metal"
if [ ! -d "$METAL_DIR" ]; then
  METAL_DIR="$ROOT_DIR/.build/checkouts/mlx-swift/Source/Cmlx/mlx-generated/metal"
fi
if [ ! -d "$METAL_DIR" ]; then
  if [[ "$ALLOW_MISSING_MLX_METALLIB" == "1" ]]; then
    echo "  AVISO: diretório Metal do MLX não encontrado: $METAL_DIR"
    echo "         Gerando bundle sem MLX; Modo Prompt mostrara erro em runtime."
  else
    echo "  ERRO: diretório Metal do MLX não encontrado: $METAL_DIR"
    echo "        Rode swift package resolve/swift build antes de empacotar."
    exit 1
  fi
elif ! xcrun -sdk macosx metal --version >/dev/null 2>&1; then
  if [[ "$ALLOW_MISSING_MLX_METALLIB" == "1" ]]; then
    echo "  AVISO: Metal Toolchain ausente."
    echo "         Gerando bundle sem MLX; Modo Prompt mostrara erro em runtime."
  else
    echo "  ERRO: Metal Toolchain ausente."
    echo "        Rode: xcodebuild -downloadComponent MetalToolchain"
    echo "        Sem mlx.metallib, o Modo Prompt/LLM nao pode inicializar com seguranca."
    exit 1
  fi
else
  MLX_AIR_DIR="$(mktemp -d)"
  find "$METAL_DIR" -name "*.metal" -exec sh -c '
    xcrun -sdk macosx metal -c "$1" -I "$2" -o "$3/$(basename "$1" .metal).air" 2>/dev/null
  ' _ {} "$METAL_DIR" "$MLX_AIR_DIR" \;
  # zsh nullglob qualifier (N) — array vazio se não houver matches, sem erro
  air_files=( "$MLX_AIR_DIR"/*.air(N) )
  if (( ${#air_files} > 0 )); then
    xcrun -sdk macosx metallib "${air_files[@]}" -o "$MACOS_DIR/mlx.metallib" 2>/dev/null
    echo "  mlx.metallib gerado ($(du -h "$MACOS_DIR/mlx.metallib" | cut -f1)) — ${#air_files} shaders"
  else
    rm -rf "$MLX_AIR_DIR"
    if [[ "$ALLOW_MISSING_MLX_METALLIB" == "1" ]]; then
      echo "  AVISO: nenhum .air gerado; bundle sera criado sem MLX."
    else
      echo "  ERRO: nenhum .air gerado; nao foi possivel criar mlx.metallib"
      exit 1
    fi
  fi
  rm -rf "$MLX_AIR_DIR"
fi

if [[ ! -s "$MACOS_DIR/mlx.metallib" ]]; then
  if [[ "$ALLOW_MISSING_MLX_METALLIB" == "1" ]]; then
    echo "  AVISO: mlx.metallib ausente no bundle final"
  else
    echo "  ERRO: mlx.metallib ausente no bundle final"
    exit 1
  fi
fi

# Assina o ffmpeg embutido ANTES do app (requisito do hardened runtime)
if [[ -f "$MACOS_DIR/ffmpeg" ]]; then
  echo "==> Re-assinando ffmpeg embutido"
  codesign --remove-signature "$MACOS_DIR/ffmpeg" 2>/dev/null || true
  codesign \
    --force \
    --sign "$SIGNING_IDENTITY" \
    --options runtime \
    --timestamp=none \
    "$MACOS_DIR/ffmpeg"
fi

echo "==> Assinando app com '$SIGNING_IDENTITY'"
codesign \
  --force \
  --deep \
  --sign "$SIGNING_IDENTITY" \
  --entitlements "$ENTITLEMENTS" \
  --timestamp=none \
  "$APP_DIR"

echo "==> Verificando assinatura"
codesign --verify --deep --strict "$APP_DIR"

echo
echo "App pronto em:"
echo "  $APP_DIR"

if [[ "$GENERATE_DMG" == "1" ]]; then
  echo "==> Gerando DMG em $DIST_DIR"
  mkdir -p "$DIST_DIR"
  VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$CONTENTS_DIR/Info.plist" 2>/dev/null || echo '0.0.0')"
  DMG_PATH="$DIST_DIR/${APP_NAME}-${VERSION}.dmg"
  STAGING_DIR="$(mktemp -d)"
  cp -R "$APP_DIR" "$STAGING_DIR/"
  ln -s /Applications "$STAGING_DIR/Applications"
  rm -f "$DMG_PATH"
  hdiutil create \
    -volname "$APP_NAME" \
    -srcfolder "$STAGING_DIR" \
    -ov \
    -format UDZO \
    "$DMG_PATH"
  rm -rf "$STAGING_DIR"

  # Mantém apenas o último DMG em build/dist/, removendo versões anteriores.
  old_dmgs=( "$DIST_DIR"/${APP_NAME}-*.dmg(N) )
  for old_dmg in "${old_dmgs[@]}"; do
    if [[ "$old_dmg" != "$DMG_PATH" ]]; then
      rm -f "$old_dmg"
    fi
  done

  echo "DMG pronto em:"
  echo "  $DMG_PATH"
fi
