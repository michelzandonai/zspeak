# Versionamento do zspeak

Versão atual do app: `1.0.108`.

## Regra padrão

A cada alteração implementada e entregue no projeto, incrementar sempre o último nível da versão:

- `1.0.3` -> `1.0.4`
- `1.0.4` -> `1.0.5`
- `1.0.5` -> `1.0.6`

Essa é a regra padrão até o usuário pedir explicitamente para incrementar o segundo nível.

## Segundo nível

Quando o usuário pedir para incrementar o segundo nível, subir a versão minor e reiniciar o patch:

- `1.0.x` -> `1.1.0`
- `1.1.x` -> `1.2.0`

## Arquivos de versão

Ao atualizar a versão dos apps, manter todos os arquivos abaixo sincronizados:

| Plataforma / pacote | Arquivo | Chaves / campos |
|---|---|---|
| macOS app | `zspeak/Info.plist` | `CFBundleShortVersionString` (ex.: `1.0.108`), `CFBundleVersion` (ex.: `208`) |
| iOS app | `ios/ZSpeakIOS/Info.plist` | `CFBundleShortVersionString`, `CFBundleVersion` |
| iOS keyboard extension | `ios/ZSpeakKeyboard/Info.plist` | `CFBundleShortVersionString`, `CFBundleVersion` |
| iOS Xcode project | `ios/ZSpeakIOS.xcodeproj/project.pbxproj` | `MARKETING_VERSION`, `CURRENT_PROJECT_VERSION` (todas as configurações) |
| Android app | `android/app/build.gradle.kts` | `versionName`, `versionCode` |
| Windows app | `windows/src/ZSpeak.App/ZSpeak.App.csproj` | `<Version>`, `<AssemblyVersion>`, `<FileVersion>` |
| Windows installer | `windows/installer/zspeak.iss` | `#define MyAppVersion` (deve acompanhar `ZSpeak.App.csproj`) |
| Cloud API | `cloud/package.json` | `"version"` |
| Site | `site/package.json` | `"version"` |
| Docs Windows | `windows/README.md` | Referencia `<versao>` via `ZSpeak.App.csproj` (não fixar número) |

> **Atenção:** `windows/installer/zspeak.iss` (`1.0.103`), `cloud/package.json` (`1.0.96`) e `site/package.json` (`1.0.54`) estão defasados em relação aos apps (`1.0.108` / build `208`) e devem ser alinhados no próprio fluxo de release/empacotamento.
