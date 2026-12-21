#!/usr/bin/env bash
set -euo pipefail

# Script de publicação OTA automática para iOS (Ad Hoc) e Android (Release assinado) via edge HTTPS da VPS.
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_GROUP="group.com.michelzandonai.zspeak"
OTA_ENV_FILE="${ZSPEAK_OTA_ENV_FILE:-$HOME/.config/zspeak/ota.env}"
NOTES=""
ROTATE_TOKEN=0
ALLOW_DEBUG_APK=0

# Carrega configuração externa fora do git (~/.config/zspeak/ota.env) preservando overrides já definidos no ambiente.
load_env_defaults() {
  local env_file="$1"
  [[ -f "$env_file" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    # Ignora linhas vazias e comentários.
    [[ "$line" =~ ^[[:space:]]*$ || "$line" =~ ^[[:space:]]*# ]] && continue
    if [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
      local key="${BASH_REMATCH[2]}"
      local val="${BASH_REMATCH[3]}"
      # Remove aspas simples/duplas envolvendo o valor.
      val="${val%$'\r'}"
      if [[ "$val" =~ ^\"(.*)\"$ ]]; then
        val="${BASH_REMATCH[1]}"
      elif [[ "$val" =~ ^\'(.*)\'$ ]]; then
        val="${BASH_REMATCH[1]}"
      fi
      if [[ -z "${!key+x}" ]]; then
        export "${key}=${val}"
      fi
    fi
  done < "$env_file"
}

load_env_defaults "$OTA_ENV_FILE"

usage() {
  cat >&2 <<EOF
Uso: $0 [--notes "texto"] [--rotate-token] [--allow-debug-apk]

Variáveis obrigatórias (via ambiente ou ${OTA_ENV_FILE}):
  ZSPEAK_OTA_VPS_HOST              Ex.: root@seu-servidor
  ZSPEAK_OTA_DOMAIN                Ex.: zspeak.exemplo.com:8444
  ZSPEAK_IOS_TEAM_ID               Apple Developer Team ID
  ZSPEAK_IOS_DEVICE_UDID           UDID provisionado para validação do perfil Ad Hoc
  ZSPEAK_ANDROID_KEYSTORE_PATH     Caminho do keystore Android (.jks/.keystore)
  ZSPEAK_ANDROID_KEYSTORE_PASSWORD Senha do keystore Android
  ZSPEAK_ANDROID_KEY_ALIAS         Alias da chave release Android
  ZSPEAK_ANDROID_KEY_PASSWORD      Senha da chave release Android

Variável opcional:
  JAVA_HOME                        Caminho do JDK 17 (se ausente, usa /usr/libexec/java_home -v 17)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --notes)
      NOTES="${2:-}"
      shift 2
      ;;
    --rotate-token)
      ROTATE_TOKEN=1
      shift
      ;;
    --allow-debug-apk)
      ALLOW_DEBUG_APK=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Argumento inválido: $1" >&2
      usage
      exit 1
      ;;
  esac
done

VPS_HOST="${ZSPEAK_OTA_VPS_HOST:-}"
VPS_DOMAIN="${ZSPEAK_OTA_DOMAIN:-}"
TEAM_ID="${ZSPEAK_IOS_TEAM_ID:-}"
EXPECTED_UDID="${ZSPEAK_IOS_DEVICE_UDID:-}"
JAVA_HOME_PATH=""

resolve_java17_home() {
  if [[ -n "${JAVA_HOME:-}" ]]; then
    if [[ ! -x "${JAVA_HOME}/bin/java" ]]; then
      echo "ERRO: JAVA_HOME definido, mas ${JAVA_HOME}/bin/java não existe ou não é executável." >&2
      return 1
    fi
    printf '%s' "$JAVA_HOME"
    return 0
  fi
  if [[ -x /usr/libexec/java_home ]]; then
    local resolved=""
    if resolved="$(/usr/libexec/java_home -v 17 2>/dev/null)" && [[ -n "$resolved" && -x "${resolved}/bin/java" ]]; then
      printf '%s' "$resolved"
      return 0
    fi
  fi
  echo "ERRO: JDK 17 não encontrado. Instale um JDK 17 ou exporte JAVA_HOME apontando para ele." >&2
  return 1
}

MISSING_VARS=()
[[ -n "$VPS_HOST" ]] || MISSING_VARS+=("ZSPEAK_OTA_VPS_HOST")
[[ -n "$VPS_DOMAIN" ]] || MISSING_VARS+=("ZSPEAK_OTA_DOMAIN")
[[ -n "$TEAM_ID" ]] || MISSING_VARS+=("ZSPEAK_IOS_TEAM_ID")
[[ -n "$EXPECTED_UDID" ]] || MISSING_VARS+=("ZSPEAK_IOS_DEVICE_UDID")

if [[ ${#MISSING_VARS[@]} -gt 0 ]]; then
  echo "ERRO: variáveis obrigatórias ausentes: ${MISSING_VARS[*]}" >&2
  echo "Configure-as no ambiente ou em ${OTA_ENV_FILE}." >&2
  exit 1
fi

HAS_ANDROID_SIGNING=0
if [[ -n "${ZSPEAK_ANDROID_KEYSTORE_PATH:-}" && -n "${ZSPEAK_ANDROID_KEYSTORE_PASSWORD:-}" && -n "${ZSPEAK_ANDROID_KEY_ALIAS:-}" && -n "${ZSPEAK_ANDROID_KEY_PASSWORD:-}" ]]; then
  if [[ ! -f "$ZSPEAK_ANDROID_KEYSTORE_PATH" ]]; then
    echo "ERRO: keystore Android não encontrado em ZSPEAK_ANDROID_KEYSTORE_PATH=${ZSPEAK_ANDROID_KEYSTORE_PATH}" >&2
    exit 1
  fi
  HAS_ANDROID_SIGNING=1
elif [[ "$ALLOW_DEBUG_APK" != "1" ]]; then
  echo "ERRO: assinatura release do Android não configurada (ZSPEAK_ANDROID_KEYSTORE_PATH/PASSWORD/ALIAS/KEY_PASSWORD)." >&2
  echo "Configure o keystore em ${OTA_ENV_FILE} ou passe --allow-debug-apk apenas para teste temporário." >&2
  exit 1
fi

FREE_GB="$(df -k / | awk 'NR==2 {printf "%d", $4/1024/1024}')"
if [[ "$FREE_GB" -lt 20 ]]; then
  echo "Espaço livre insuficiente em /: ${FREE_GB} GB (mínimo 20 GB)." >&2
  exit 1
fi

JAVA_HOME_PATH="$(resolve_java17_home)" || exit 1

IOS_VERSION="$(plutil -extract CFBundleShortVersionString raw "$ROOT_DIR/ios/ZSpeakIOS/Info.plist")"
IOS_BUILD="$(plutil -extract CFBundleVersion raw "$ROOT_DIR/ios/ZSpeakIOS/Info.plist")"
ANDROID_VERSION="$(sed -nE 's/^[[:space:]]*versionName = "([^"]+)"/\1/p' "$ROOT_DIR/android/app/build.gradle.kts" | head -n 1)"
ANDROID_BUILD="$(sed -nE 's/^[[:space:]]*versionCode = ([0-9]+)/\1/p' "$ROOT_DIR/android/app/build.gradle.kts" | head -n 1)"

if [[ "$IOS_VERSION" != "$ANDROID_VERSION" || "$IOS_BUILD" != "$ANDROID_BUILD" ]]; then
  echo "Divergência de versão: iOS=${IOS_VERSION}(${IOS_BUILD}) vs Android=${ANDROID_VERSION}(${ANDROID_BUILD})" >&2
  exit 1
fi

if [[ -z "$NOTES" ]]; then
  NOTES="Atualização OTA do zspeak v${IOS_VERSION}."
fi

TMP_DIR="$(mktemp -d /tmp/zspeak-ota-publish-XXXXXX)"
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT INT TERM

# Lê, inicializa ou rotaciona o token do canal OTA na VPS via `openssl rand -hex 16` (zero segredo no git).
OTA_TOKEN="$(ssh -o BatchMode=yes -o ConnectTimeout=8 "$VPS_HOST" "ROTATE_TOKEN='${ROTATE_TOKEN}' bash -s" << 'REMOTE'
set -euo pipefail
mkdir -p /opt/zspeak
if [[ "${ROTATE_TOKEN}" == "1" || ! -s /opt/zspeak/ota-channel.token ]]; then
  openssl rand -hex 16 > /opt/zspeak/ota-channel.token
  chmod 600 /opt/zspeak/ota-channel.token
fi
tr -d '[:space:]' < /opt/zspeak/ota-channel.token
REMOTE
)"
if [[ ! "$OTA_TOKEN" =~ ^[0-9a-fA-F]{32,64}$ ]]; then
  echo "ERRO: token OTA retornado pela VPS é inválido." >&2
  exit 1
fi
BASE_OTA_URL="https://${VPS_DOMAIN}/ota/${OTA_TOKEN}"

if [[ "$HAS_ANDROID_SIGNING" == "1" ]]; then
  echo "==> Gerando APK Android Release assinado v${ANDROID_VERSION} (${ANDROID_BUILD})..."
  JAVA_HOME="$JAVA_HOME_PATH" "$ROOT_DIR/android/gradlew" -p "$ROOT_DIR/android" assembleRelease --no-daemon --console=plain
  APK_SRC="$ROOT_DIR/android/app/build/outputs/apk/release/app-release.apk"
else
  echo "==> AVISO: gerando APK Debug (somente porque --allow-debug-apk foi informado)..."
  JAVA_HOME="$JAVA_HOME_PATH" "$ROOT_DIR/android/gradlew" -p "$ROOT_DIR/android" assembleDebug --no-daemon --console=plain
  APK_SRC="$ROOT_DIR/android/app/build/outputs/apk/debug/app-debug.apk"
fi

if [[ ! -f "$APK_SRC" ]]; then
  echo "APK não encontrado em $APK_SRC" >&2
  exit 1
fi
APK_SHA256="$(shasum -a 256 "$APK_SRC" | awk '{print $1}')"

mkdir -p "$TMP_DIR/stage" "$TMP_DIR/inspect"
sips -z 57 57 "$ROOT_DIR/ios/Shared/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png" --out "$TMP_DIR/stage/icon-57.png" >/dev/null
sips -z 512 512 "$ROOT_DIR/ios/Shared/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png" --out "$TMP_DIR/stage/icon-512.png" >/dev/null

echo "==> Arquivando iOS v${IOS_VERSION} (${IOS_BUILD})..."
if ! xcodebuild \
  -project "$ROOT_DIR/ios/ZSpeakIOS.xcodeproj" \
  -scheme ZSpeakIOS \
  -configuration Release \
  -destination "generic/platform=iOS" \
  -archivePath "$TMP_DIR/ZSpeakIOS.xcarchive" \
  -derivedDataPath "$TMP_DIR/dd" \
  -allowProvisioningUpdates \
  archive > "$TMP_DIR/archive.log" 2>&1; then
  tail -n 60 "$TMP_DIR/archive.log" >&2
  exit 1
fi

cat > "$TMP_DIR/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>ad-hoc</string>
    <key>teamID</key>
    <string>${TEAM_ID}</string>
    <key>signingStyle</key>
    <string>automatic</string>
    <key>stripSwiftSymbols</key>
    <true/>
    <key>compileBitcode</key>
    <false/>
    <key>manifest</key>
    <dict>
        <key>appURL</key>
        <string>${BASE_OTA_URL}/ZSpeakIOS.ipa</string>
        <key>displayImageURL</key>
        <string>${BASE_OTA_URL}/icon-57.png</string>
        <key>fullSizeImageURL</key>
        <string>${BASE_OTA_URL}/icon-512.png</string>
    </dict>
</dict>
</plist>
EOF

echo "==> Exportando IPA Ad Hoc..."
if ! xcodebuild -exportArchive \
  -archivePath "$TMP_DIR/ZSpeakIOS.xcarchive" \
  -exportPath "$TMP_DIR/export" \
  -exportOptionsPlist "$TMP_DIR/ExportOptions.plist" \
  -allowProvisioningUpdates > "$TMP_DIR/export.log" 2>&1; then
  tail -n 80 "$TMP_DIR/export.log" >&2
  exit 1
fi

IPA_FILE="$(find "$TMP_DIR/export" -maxdepth 1 -name "*.ipa" | head -n 1)"
if [[ -z "$IPA_FILE" ]]; then
  echo "IPA não encontrado após exportArchive." >&2
  exit 1
fi

unzip -q "$IPA_FILE" -d "$TMP_DIR/inspect"
APP_BUNDLE="$TMP_DIR/inspect/Payload/ZSpeakIOS.app"
IPA_VER="$(plutil -extract CFBundleShortVersionString raw "$APP_BUNDLE/Info.plist")"
IPA_BID="$(plutil -extract CFBundleIdentifier raw "$APP_BUNDLE/Info.plist")"
if [[ "$IPA_VER" != "$IOS_VERSION" || "$IPA_BID" != "com.michelzandonai.zspeak.ios" ]]; then
  echo "Metadata do IPA divergente: ver=${IPA_VER} bid=${IPA_BID}" >&2
  exit 1
fi

python3 - "$APP_BUNDLE" "$EXPECTED_UDID" "$APP_GROUP" "$TEAM_ID" << 'PY'
import os, plistlib, subprocess, sys
app, udid, grp, team_id = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
expected_kc_group = f"{team_id}.com.michelzandonai.zspeak.shared"
for label, rel, bin_rel in [
    ("app", "embedded.mobileprovision", "."),
    ("keyboard", "PlugIns/ZSpeakKeyboard.appex/embedded.mobileprovision", "PlugIns/ZSpeakKeyboard.appex"),
]:
    path = os.path.join(app, rel)
    raw = subprocess.check_output(["security", "cms", "-D", "-i", path], stderr=subprocess.DEVNULL)
    d = plistlib.loads(raw)
    devs = d.get("ProvisionedDevices", [])
    ent = d.get("Entitlements", {})
    groups = ent.get("com.apple.security.application-groups", [])
    profile_kc = ent.get("keychain-access-groups", [])
    has_profile_kc = any(
        g == expected_kc_group or g == f"{team_id}.*"
        for g in profile_kc
    )
    target_path = os.path.join(app, bin_rel)
    signed_ent_raw = subprocess.check_output(
        ["codesign", "-d", "--entitlements", "-", "--xml", target_path],
        stderr=subprocess.DEVNULL,
    )
    signed_ent = plistlib.loads(signed_ent_raw)
    signed_kc = signed_ent.get("keychain-access-groups", [])
    has_signed_kc = expected_kc_group in signed_kc
    gta = ent.get("get-task-allow")
    print(
        f"PROFILE_{label}: has_udid={udid in devs} has_group={grp in groups} "
        f"has_profile_kc={has_profile_kc} has_signed_kc={has_signed_kc} get_task_allow={gta}"
    )
    if udid not in devs or grp not in groups or not has_profile_kc or not has_signed_kc:
        sys.exit(2)
PY

codesign --verify --deep --strict "$APP_BUNDLE"
KEYBOARD_APPEX="$APP_BUNDLE/PlugIns/ZSpeakKeyboard.appex"
if find "$KEYBOARD_APPEX" -iname "*FluidAudio*" -o -iname "*NemoTextProcessing*" -o -iname "*LuxTts*" | grep -q .; then
  echo "ZSpeakKeyboard.appex contém dependências pesadas indevidas." >&2
  exit 1
fi
cp "$IPA_FILE" "$TMP_DIR/stage/ZSpeakIOS.ipa"
cp "$APK_SRC" "$TMP_DIR/stage/zspeak-android.apk"
IPA_SIZE_BYTES="$(stat -f '%z' "$TMP_DIR/stage/ZSpeakIOS.ipa")"
IPA_SIZE_MB="$(python3 -c 'import sys; print(max(1, round(int(sys.argv[1]) / (1024 * 1024))))' "$IPA_SIZE_BYTES")"
echo "IPA_SIZE=${IPA_SIZE_BYTES} bytes (~${IPA_SIZE_MB} MB)"

cat > "$TMP_DIR/stage/manifest.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>items</key>
    <array>
        <dict>
            <key>assets</key>
            <array>
                <dict>
                    <key>kind</key>
                    <string>software-package</string>
                    <key>url</key>
                    <string>${BASE_OTA_URL}/ZSpeakIOS.ipa?v=${IOS_VERSION}-${IOS_BUILD}</string>
                </dict>
                <dict>
                    <key>kind</key>
                    <string>display-image</string>
                    <key>url</key>
                    <string>${BASE_OTA_URL}/icon-57.png</string>
                </dict>
                <dict>
                    <key>kind</key>
                    <string>full-size-image</string>
                    <key>url</key>
                    <string>${BASE_OTA_URL}/icon-512.png</string>
                </dict>
            </array>
            <key>metadata</key>
            <dict>
                <key>bundle-identifier</key>
                <string>com.michelzandonai.zspeak.ios</string>
                <key>bundle-version</key>
                <string>${IOS_VERSION}</string>
                <key>kind</key>
                <string>software</string>
                <key>title</key>
                <string>zspeak</string>
            </dict>
        </dict>
    </array>
</dict>
</plist>
EOF
plutil -lint "$TMP_DIR/stage/manifest.plist"

MANIFEST_QUERY_URL="${BASE_OTA_URL}/manifest.plist"
ENCODED_MANIFEST_URL="$(python3 -c 'import urllib.parse, sys; print(urllib.parse.quote(sys.argv[1], safe=""))' "${MANIFEST_QUERY_URL}")"
ITMS_URL="itms-services://?action=download-manifest&url=${ENCODED_MANIFEST_URL}"
ITMS_HTML_URL="itms-services://?action=download-manifest&amp;url=${ENCODED_MANIFEST_URL}"

python3 - "$TMP_DIR/stage/latest.json" "$IOS_VERSION" "$IOS_BUILD" "$ANDROID_VERSION" "$ANDROID_BUILD" "$NOTES" "$BASE_OTA_URL" "$ITMS_URL" "$APK_SHA256" "$MANIFEST_QUERY_URL" << 'PY'
import datetime, json, sys
out_path, ios_ver, ios_build, and_ver, and_build, notes, base_url, itms_url, sha, manifest_query_url = sys.argv[1:]
payload = {
    "ok": True,
    "version": ios_ver,
    "build": int(ios_build),
    "publishedAt": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "notes": notes,
    "ios": {
        "version": ios_ver,
        "build": int(ios_build),
        "manifestUrl": manifest_query_url,
        "installUrl": itms_url,
        "pageUrl": f"{base_url}/",
    },
    "android": {
        "version": and_ver,
        "versionCode": int(and_build),
        "apkUrl": f"{base_url}/zspeak-android.apk?v={and_ver}-{and_build}",
        "sha256": sha,
    },
}
with open(out_path, "w", encoding="utf-8") as fh:
    json.dump(payload, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
PY

NOTES_ESCAPED="$(python3 -c 'import html, sys; print(html.escape(sys.argv[1]))' "$NOTES")"
cat > "$TMP_DIR/stage/index.html" <<EOF
<!doctype html>
<html lang="pt-BR">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover" />
  <title>Instalar zspeak v${IOS_VERSION}</title>
  <style>
    :root { color-scheme: dark; }
    * { box-sizing: border-box; }
    body {
      margin: 0;
      min-height: 100dvh;
      font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif;
      background: #0d1117;
      color: #f0f6fc;
      display: flex;
      align-items: center;
      justify-content: center;
      padding: 24px 16px;
    }
    .card {
      width: 100%;
      max-width: 420px;
      background: #161b22;
      border: 1px solid #30363d;
      border-radius: 20px;
      padding: 24px;
      text-align: center;
      box-shadow: 0 18px 40px rgba(0, 0, 0, 0.45);
    }
    .icon {
      width: 76px;
      height: 76px;
      border-radius: 18px;
      margin: 0 auto 14px;
      display: block;
    }
    h1 { margin: 0 0 6px; font-size: 22px; font-weight: 700; }
    .ver {
      display: inline-block;
      padding: 3px 10px;
      border-radius: 999px;
      background: #1f2937;
      border: 1px solid #374151;
      font-size: 13px;
      color: #93c5fd;
      margin-bottom: 12px;
    }
    .notes {
      margin: 0 0 16px;
      font-size: 13px;
      color: #cbd5e1;
      line-height: 1.45;
    }
    .btn {
      display: block;
      width: 100%;
      padding: 15px 16px;
      border-radius: 14px;
      font-size: 16px;
      font-weight: 600;
      text-decoration: none;
      margin-bottom: 12px;
    }
    .btn-primary { background: #2563eb; color: #ffffff; }
    .btn-secondary {
      background: #21262d;
      color: #e6edf3;
      border: 1px solid #30363d;
    }
    .note {
      margin: 14px 0 0;
      font-size: 13px;
      line-height: 1.45;
      color: #9ca3af;
    }
    .note strong { color: #f3f4f6; }
    .status-box {
      display: none;
      margin: 12px 0 0;
      padding: 10px 12px;
      border-radius: 12px;
      background: #0f2942;
      border: 1px solid #1d4ed8;
      color: #bae6fd;
      font-size: 13px;
      line-height: 1.4;
      text-align: left;
    }
  </style>
</head>
<body>
  <main class="card">
    <img class="icon" src="./icon-512.png" alt="zspeak" />
    <h1>zspeak</h1>
    <div class="ver">v${IOS_VERSION} • Instalação OTA</div>
    <p class="notes">${NOTES_ESCAPED}</p>
    <a id="iosInstallBtn" class="btn btn-primary" href="${ITMS_HTML_URL}">Instalar zspeak v${IOS_VERSION} no iPhone</a>
    <a class="btn btn-secondary" href="./zspeak-android.apk?v=${ANDROID_VERSION}-${ANDROID_BUILD}">Baixar zspeak v${ANDROID_VERSION} (Android APK)</a>
    <div id="installFeedback" class="status-box">Confirme em <strong>Instalar</strong> no alerta do iOS — pacote de ~${IPA_SIZE_MB} MB será aplicado automaticamente em segundos.</div>
    <p class="note">No iPhone, abra esta página pelo <strong>Safari</strong>, toque no botão azul e confirme em <strong>Instalar</strong>. A atualização mantém seus dados e configurações.</p>
  </main>
  <script>
    document.getElementById("iosInstallBtn")?.addEventListener("click", function () {
      var box = document.getElementById("installFeedback");
      if (box) { box.style.display = "block"; }
    });
  </script>
</body>
</html>
EOF

echo "==> Enviando artefatos para VPS..."
STAGE_REMOTE="/opt/zspeak/ota.staging.$$"
ssh -o BatchMode=yes -o ConnectTimeout=8 "$VPS_HOST" "mkdir -p '$STAGE_REMOTE' /opt/zspeak/ota && chmod 755 '$STAGE_REMOTE' /opt/zspeak/ota"
scp -q "$TMP_DIR/stage/index.html" "$TMP_DIR/stage/manifest.plist" "$TMP_DIR/stage/ZSpeakIOS.ipa" "$TMP_DIR/stage/icon-57.png" "$TMP_DIR/stage/icon-512.png" "$TMP_DIR/stage/zspeak-android.apk" "$TMP_DIR/stage/latest.json" "${VPS_HOST}:${STAGE_REMOTE}/"

ssh -o BatchMode=yes -o ConnectTimeout=8 "$VPS_HOST" "OTA_TOKEN='$OTA_TOKEN' STAGE_REMOTE='$STAGE_REMOTE' VPS_DOMAIN='$VPS_DOMAIN' bash -s" << 'REMOTE'
set -euo pipefail
chmod 644 "$STAGE_REMOTE"/*
mv -f "$STAGE_REMOTE"/* /opt/zspeak/ota/
rmdir "$STAGE_REMOTE"
chmod 644 /opt/zspeak/ota/*

NGINX_BACKUP="/opt/zspeak/nginx.conf.bak.$(date -u +%Y%m%dT%H%M%SZ).$$"
cp -p /opt/zspeak/nginx.conf "$NGINX_BACKUP"

python3 - "$OTA_TOKEN" "$VPS_DOMAIN" << 'PY'
import re, sys
tok, domain = sys.argv[1], sys.argv[2]
path = "/opt/zspeak/nginx.conf"
conf = open(path).read()
if "__OTA_TOKEN__" in conf:
    conf = conf.replace("__OTA_TOKEN__", tok)
else:
    if "client_body_buffer_size 512k;" not in conf:
        conf = re.sub(
            r"(location\s*=\s*/v1/transcribe\s*\{[^\}]*?client_max_body_size\s+25m;)",
            r"\1\n            client_body_buffer_size 512k;",
            conf,
            count=1,
            flags=re.S,
        )
    conf = re.sub(r"\n?[ \t]*# zspeak-ota-auth-start.*?# zspeak-ota-auth-end\n?", "\n", conf, flags=re.S)
    conf = re.sub(r"\n?[ \t]*# zspeak-ota-start.*?# zspeak-ota-end\n?", "\n", conf, flags=re.S)

    block = f"""        # zspeak-ota-auth-start
        location = /_zspeak_auth {{
            internal;
            proxy_pass http://127.0.0.1:48731/v1/ping;
            proxy_pass_request_body off;
            proxy_set_header Content-Length "";
            proxy_set_header Connection "";
            proxy_http_version 1.1;
            proxy_set_header Authorization $http_authorization;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $remote_addr;
        }}

        location = /v1/ota/latest {{
            limit_req zone=zspeak_api burst=15 nodelay;
            auth_request /_zspeak_auth;
            alias /opt/zspeak/ota/latest.json;
            default_type "application/json; charset=utf-8";
            add_header Strict-Transport-Security "max-age=63072000; includeSubDomains" always;
            add_header X-Content-Type-Options "nosniff" always;
            add_header X-Frame-Options "DENY" always;
            add_header Referrer-Policy "no-referrer" always;
            add_header Cache-Control "no-store" always;
        }}
        # zspeak-ota-auth-end

        # zspeak-ota-start
        location = /ota/{tok} {{
            return 302 https://{domain}/ota/{tok}/;
        }}
        location = /ota/{tok}/ {{
            alias /opt/zspeak/ota/;
            index index.html;
            default_type "text/html; charset=utf-8";
            add_header Strict-Transport-Security "max-age=63072000; includeSubDomains" always;
            add_header X-Content-Type-Options "nosniff" always;
            add_header X-Frame-Options "DENY" always;
            add_header Referrer-Policy "no-referrer" always;
            add_header Cache-Control "no-store" always;
        }}
        location = /ota/{tok}/index.html {{
            alias /opt/zspeak/ota/index.html;
            default_type "text/html; charset=utf-8";
            add_header Strict-Transport-Security "max-age=63072000; includeSubDomains" always;
            add_header X-Content-Type-Options "nosniff" always;
            add_header X-Frame-Options "DENY" always;
            add_header Referrer-Policy "no-referrer" always;
            add_header Cache-Control "no-store" always;
        }}
        location = /ota/{tok}/manifest.plist {{
            alias /opt/zspeak/ota/manifest.plist;
            default_type application/xml;
            add_header Strict-Transport-Security "max-age=63072000; includeSubDomains" always;
            add_header X-Content-Type-Options "nosniff" always;
            add_header X-Frame-Options "DENY" always;
            add_header Referrer-Policy "no-referrer" always;
            add_header Cache-Control "no-store" always;
        }}
        location = /ota/{tok}/ZSpeakIOS.ipa {{
            alias /opt/zspeak/ota/ZSpeakIOS.ipa;
            default_type application/octet-stream;
            add_header Strict-Transport-Security "max-age=63072000; includeSubDomains" always;
            add_header X-Content-Type-Options "nosniff" always;
            add_header X-Frame-Options "DENY" always;
            add_header Referrer-Policy "no-referrer" always;
            add_header Cache-Control "no-store" always;
        }}
        location = /ota/{tok}/icon-57.png {{
            alias /opt/zspeak/ota/icon-57.png;
            default_type image/png;
        }}
        location = /ota/{tok}/icon-512.png {{
            alias /opt/zspeak/ota/icon-512.png;
            default_type image/png;
        }}
        location = /ota/{tok}/zspeak-android.apk {{
            alias /opt/zspeak/ota/zspeak-android.apk;
            default_type application/vnd.android.package-archive;
            add_header Strict-Transport-Security "max-age=63072000; includeSubDomains" always;
            add_header X-Content-Type-Options "nosniff" always;
            add_header X-Frame-Options "DENY" always;
            add_header Referrer-Policy "no-referrer" always;
            add_header Cache-Control "no-store" always;
        }}
        # zspeak-ota-end

"""
    m = re.search(r"([ \t]*)location\s+/\s*\{", conf)
    if not m:
        raise SystemExit("location / nao encontrada em nginx.conf")
    idx = m.start()
    conf = conf[:idx] + block + conf[idx:]
open(path, "w").write(conf)
PY

if ! docker run --rm \
  -v /opt/zspeak/nginx.conf:/etc/nginx/nginx.conf:ro \
  -v /etc/letsencrypt:/etc/letsencrypt:ro \
  -v /opt/zspeak/ota:/opt/zspeak/ota:ro \
  nginx:alpine nginx -t; then
  cp -p "$NGINX_BACKUP" /opt/zspeak/nginx.conf
  echo "NGINX_TEST_FAILED_RESTORED backup=$NGINX_BACKUP" >&2
  exit 1
fi

if docker inspect --format '{{range .Mounts}}{{.Destination}} {{end}}' zspeak-edge 2>/dev/null | grep -q '/opt/zspeak/ota'; then
  docker exec zspeak-edge nginx -s reload
else
  docker rm -f zspeak-edge >/dev/null 2>&1 || true
  docker run -d \
    --name zspeak-edge \
    --network host \
    --read-only \
    --memory 32m \
    --cpus 0.25 \
    --restart unless-stopped \
    --tmpfs /tmp:size=32m \
    --tmpfs /var/cache/nginx:size=32m \
    --tmpfs /var/run:size=4m \
    -v /opt/zspeak/nginx.conf:/etc/nginx/nginx.conf:ro \
    -v /etc/letsencrypt:/etc/letsencrypt:ro \
    -v /opt/zspeak/ota:/opt/zspeak/ota:ro \
    nginx:alpine >/dev/null
fi
rm -f "$NGINX_BACKUP"
REMOTE

sleep 1
echo "==> Validando endpoints HTTPS na VPS..."

# Resolve o token Bearer do Remote Bridge: env var -> Keychain do macOS -> fallback seguro de plist legado.
resolve_local_bridge_token() {
  if [[ -n "${ZSPEAK_REMOTE_BRIDGE_TOKEN:-}" ]]; then
    printf '%s' "$ZSPEAK_REMOTE_BRIDGE_TOKEN"
    return 0
  fi
  local kc_token=""
  kc_token="$(security find-generic-password -s "com.zspeak.app.remoteBridge" -a "authToken" -w 2>/dev/null || true)"
  if [[ -n "$kc_token" ]]; then
    printf '%s' "$kc_token"
    return 0
  fi
  python3 - << 'PY'
import os, plistlib
for plist_path in (
    os.path.expanduser("~/Library/Preferences/com.zspeak.app.plist"),
    os.path.expanduser("~/Library/Preferences/com.michelzandonai.zspeak.plist"),
):
    if os.path.exists(plist_path):
        try:
            with open(plist_path, "rb") as fh:
                tok = plistlib.load(fh).get("remoteBridge.token", "")
            if tok:
                print(tok, end="")
                break
        except Exception:
            pass
PY
}

BRIDGE_TOKEN="$(resolve_local_bridge_token)"
UNAUTH_OTA_CODE="$(curl -sS -o /dev/null -w '%{http_code}' "https://${VPS_DOMAIN}/v1/ota/latest")"
AUTH_OTA_CODE="$(BRIDGE_TOKEN="$BRIDGE_TOKEN" python3 - "https://${VPS_DOMAIN}/v1/ota/latest" "$TMP_DIR/latest-check.json" "$IOS_VERSION" "$IOS_BUILD" "$ANDROID_BUILD" "$APK_SHA256" << 'PY'
import json, os, sys, urllib.request, urllib.error
url, out_file, exp_ver, exp_ios_b, exp_and_b, exp_sha = sys.argv[1:]
token = os.environ.get("BRIDGE_TOKEN", "").strip()
if not token:
    print("NO_LOCAL_TOKEN")
    sys.exit(0)
req = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}"})
try:
    with urllib.request.urlopen(req, timeout=10) as resp:
        code = resp.status
        body = resp.read()
        with open(out_file, "wb") as out_fh:
            out_fh.write(body)
        data = json.loads(body.decode("utf-8"))
        assert data.get("version") == exp_ver
        assert data.get("ios", {}).get("build") == int(exp_ios_b)
        assert data.get("android", {}).get("versionCode") == int(exp_and_b)
        assert data.get("android", {}).get("sha256") == exp_sha
        print(code)
except urllib.error.HTTPError as e:
    print(e.code)
PY
)"

HTML_CODE="$(curl -sS -o "$TMP_DIR/index-check.html" -w '%{http_code}' "${BASE_OTA_URL}/")"
PLIST_CODE="$(curl -sS -o "$TMP_DIR/manifest-check.plist" -w '%{http_code}' "${BASE_OTA_URL}/manifest.plist")"
IPA_CODE="$(curl -sSI "${BASE_OTA_URL}/ZSpeakIOS.ipa?v=${IOS_VERSION}-${IOS_BUILD}" | awk 'NR==1 {print $2}')"
APK_CODE="$(curl -sSI "${BASE_OTA_URL}/zspeak-android.apk?v=${ANDROID_VERSION}-${ANDROID_BUILD}" | awk 'NR==1 {print $2}')"
LEAK_JSON_CODE="$(curl -sS -o /dev/null -w '%{http_code}' "${BASE_OTA_URL}/latest.json")"
DIR_CODE="$(curl -sS -o /dev/null -w '%{http_code}' "https://${VPS_DOMAIN}/ota/")"
PING_CODE="$(curl -sS -o /dev/null -w '%{http_code}' "https://${VPS_DOMAIN}/v1/ping")"
PLIST_VER="$(plutil -extract items.0.metadata.bundle-version raw "$TMP_DIR/manifest-check.plist")"

echo "UNAUTH_OTA=$UNAUTH_OTA_CODE AUTH_OTA=$AUTH_OTA_CODE"
echo "HTML=$HTML_CODE PLIST=$PLIST_CODE (bundle-version=$PLIST_VER) IPA=$IPA_CODE APK=$APK_CODE"
echo "LEAK_JSON=$LEAK_JSON_CODE DIR_LIST=$DIR_CODE PING_UNAUTH=$PING_CODE"
echo "PUBLISHED_URL=${BASE_OTA_URL}/"

if [[ "$UNAUTH_OTA_CODE" != "401" || ( "$AUTH_OTA_CODE" != "200" && "$AUTH_OTA_CODE" != "NO_LOCAL_TOKEN" ) || "$HTML_CODE" != "200" || "$PLIST_CODE" != "200" || "$IPA_CODE" != "200" || "$APK_CODE" != "200" || "$LEAK_JSON_CODE" != "403" || "$DIR_CODE" != "403" || "$PING_CODE" != "401" || "$PLIST_VER" != "$IOS_VERSION" ]]; then
  echo "Falha na validação OTA ponta a ponta." >&2
  exit 1
fi
grep -q "itms-services://" "$TMP_DIR/index-check.html"
plutil -lint "$TMP_DIR/manifest-check.plist" >/dev/null
echo "OTA_PUBLISH_ALL_OK"
