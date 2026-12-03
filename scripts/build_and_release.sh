#!/bin/bash
set -e

# ==============================================================================
# DaPlayer - Script de Build & Release Multi-Pacote Linux
# Gera: .AppImage, .tar.gz, .deb, .rpm
# Envia automaticamente para a Release: https://github.com/jhonathanvitor/daplayer/releases/tag/daplayer
# ==============================================================================

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$PROJECT_DIR/build/linux/x64/release/bundle"
OUTPUT_DIR="$PROJECT_DIR/dist"
STAGING_DIR="$PROJECT_DIR/build/pkg_staging"
APPDIR="$PROJECT_DIR/build/AppDir"
APPIMAGETOOL="$PROJECT_DIR/build/appimagetool"

REPO_OWNER="jhonathanvitor"
REPO_NAME="daplayer"
APP_NAME="daplayer"
# Lê a versão automaticamente do pubspec.yaml (ex: "version: 1.0.1+2" -> "1.0.1")
VERSION="$(grep '^version:' "$PROJECT_DIR/pubspec.yaml" | head -n1 | awk '{print $2}' | cut -d'+' -f1 | tr -d '\r')"
VERSION="${VERSION:-1.0.0}"
RELEASE_TAG="${RELEASE_TAG:-v$VERSION}"

# O token pode vir do primeiro parâmetro ou da variável de ambiente GITHUB_TOKEN
TOKEN="${1:-$GITHUB_TOKEN}"

echo "=========================================================="
echo "   DaPlayer - Gerador de Pacotes Linux & Release GitHub   "
echo "=========================================================="
echo "Versão: $VERSION"
echo "Destino: $OUTPUT_DIR"
echo "Repositório: $REPO_OWNER/$REPO_NAME (Tag: $RELEASE_TAG)"
echo "=========================================================="

mkdir -p "$OUTPUT_DIR"

# 1. Configurar Flutter no PATH
if ! command -v flutter &> /dev/null; then
    if [ -f "$HOME/flutter/bin/flutter" ]; then
        export PATH="$HOME/flutter/bin:$PATH"
    else
        echo "Erro: Flutter SDK não encontrado em $HOME/flutter/bin"
        exit 1
    fi
fi

# 2. Compilar versão release (embutindo oauth_config.json e .env via --dart-define-from-file)
echo ""
echo ">> [1/5] Compilando DaPlayer (Linux Release)..."
cd "$PROJECT_DIR"
DART_DEFINE_ARGS=("--dart-define=APP_VERSION=$VERSION")
if [ -f "$PROJECT_DIR/oauth_config.json" ]; then
    DART_DEFINE_ARGS+=("--dart-define-from-file=oauth_config.json")
fi
if [ -f "$PROJECT_DIR/.env" ]; then
    DART_DEFINE_ARGS+=("--dart-define-from-file=.env")
fi
flutter build linux --release "${DART_DEFINE_ARGS[@]}"

if [ ! -d "$BUILD_DIR" ]; then
    echo "Erro: Diretório de compilação $BUILD_DIR não encontrado!"
    exit 1
fi

# Garante libsqlite3 no bundle para que todos os formatos incluam a biblioteca
mkdir -p "$BUILD_DIR/lib"
for sqlite_candidate in \
    "/usr/lib/x86_64-linux-gnu/libsqlite3.so.0" \
    "/usr/lib/aarch64-linux-gnu/libsqlite3.so.0" \
    "/usr/lib/libsqlite3.so.0" \
    "/usr/lib64/libsqlite3.so.0" \
    "$HOME/.local/lib/libsqlite3.so"; do
    if [ -f "$sqlite_candidate" ]; then
        cp -L "$sqlite_candidate" "$BUILD_DIR/lib/libsqlite3.so" 2>/dev/null || true
        cp -L "$sqlite_candidate" "$BUILD_DIR/lib/libsqlite3.so.0" 2>/dev/null || true
        break
    fi
done

# 3. Gerar .tar.gz
echo ""
echo ">> [2/5] Gerando arquivo portátil .tar.gz..."
TAR_FILE="$OUTPUT_DIR/daplayer-${VERSION}-linux-x86_64.tar.gz"
tar -czf "$TAR_FILE" -C "$BUILD_DIR" .
echo "✓ Gerado: $TAR_FILE ($(du -h "$TAR_FILE" | cut -f1))"

# 4. Gerar .AppImage
echo ""
echo ">> [3/5] Gerando pacote .AppImage..."
"$PROJECT_DIR/scripts/build_appimage.sh" --no-build
APPIMAGE_FILE="$OUTPUT_DIR/DaPlayer-x86_64.AppImage"

# 5. Estruturar Staging para .deb e .rpm
echo ""
echo ">> [4/5] Estruturando pacote para .deb e .rpm..."
rm -rf "$STAGING_DIR"
mkdir -p "$STAGING_DIR/opt/$APP_NAME"
mkdir -p "$STAGING_DIR/usr/bin"
mkdir -p "$STAGING_DIR/usr/share/applications"
mkdir -p "$STAGING_DIR/usr/share/pixmaps"

# Copia arquivos do bundle para /opt/daplayer
cp -r "$BUILD_DIR"/* "$STAGING_DIR/opt/$APP_NAME/"

# Cria link simbólico em /usr/bin/daplayer
ln -sf "/opt/$APP_NAME/daplayer" "$STAGING_DIR/usr/bin/daplayer"

# Copia ícone do app
if [ -f "$PROJECT_DIR/assets/icon.png" ]; then
    cp "$PROJECT_DIR/assets/icon.png" "$STAGING_DIR/usr/share/pixmaps/daplayer.png"
fi

# Cria arquivo .desktop padrão do sistema
cat << 'EOF' > "$STAGING_DIR/usr/share/applications/daplayer.desktop"
[Desktop Entry]
Name=DaPlayer
GenericName=Music Player
Comment=Player de Coletâneas e Músicas do YouTube
Exec=/usr/bin/daplayer %U
Icon=daplayer
Terminal=false
Type=Application
Categories=AudioVideo;Audio;Player;Music;
StartupWMClass=daplayer
Keywords=Music;Player;Audio;YouTube;
EOF

# Gerar .deb nativamente com dpkg-deb (não depende de fpm/ruby)
DEB_FILE="$OUTPUT_DIR/daplayer_${VERSION}_amd64.deb"
rm -f "$DEB_FILE"
DEB_STAGE="$PROJECT_DIR/build/deb_stage"
rm -rf "$DEB_STAGE"
cp -a "$STAGING_DIR" "$DEB_STAGE"
mkdir -p "$DEB_STAGE/DEBIAN"
INSTALLED_SIZE=$(du -sk "$DEB_STAGE" | awk '{print $1}')
cat << EOF > "$DEB_STAGE/DEBIAN/control"
Package: $APP_NAME
Version: $VERSION
Section: sound
Priority: optional
Architecture: amd64
Installed-Size: $INSTALLED_SIZE
Depends: libsqlite3-0, libgstreamer1.0-0, libgstreamer-plugins-base1.0-0, libgtk-3-0t64 | libgtk-3-0
Maintainer: Jhonathan Vitor <jhonathanvitor@gmail.com>
Description: DaPlayer - Player de Coletâneas e Músicas do YouTube
 Player de músicas e coletâneas com reprodução offline e sincronização na nuvem.
EOF
chmod 0755 "$DEB_STAGE/DEBIAN"
chmod 0644 "$DEB_STAGE/DEBIAN/control"
dpkg-deb --build --root-owner-group "$DEB_STAGE" "$DEB_FILE"
rm -rf "$DEB_STAGE"
echo "✓ Gerado: $DEB_FILE ($(du -h "$DEB_FILE" | cut -f1))"

# Gerar .rpm (usa fpm se operacional; senão usa rpmbuild nativo)
RPM_FILE="$OUTPUT_DIR/daplayer-${VERSION}-1.x86_64.rpm"
rm -f "$RPM_FILE"
FPM_BIN=""
if command -v fpm &> /dev/null && fpm --version &> /dev/null; then
    FPM_BIN="fpm"
elif [ -x "/usr/local/bin/fpm" ] && /usr/local/bin/fpm --version &> /dev/null; then
    FPM_BIN="/usr/local/bin/fpm"
fi

if [ -n "$FPM_BIN" ]; then
    $FPM_BIN -s dir -t rpm \
        -n "$APP_NAME" \
        -v "$VERSION" \
        -a "x86_64" \
        -d "sqlite-libs" \
        -d "gstreamer1" \
        --description "DaPlayer - Player de Coletâneas e Músicas do YouTube" \
        -C "$STAGING_DIR" \
        -p "$RPM_FILE" .
    echo "✓ Gerado: $RPM_FILE ($(du -h "$RPM_FILE" | cut -f1))"
elif command -v rpmbuild &> /dev/null; then
    RPM_TOPDIR="$PROJECT_DIR/build/rpmbuild"
    rm -rf "$RPM_TOPDIR"
    mkdir -p "$RPM_TOPDIR"/{BUILD,RPMS,SOURCES,SPECS,SRPMS}
    cat << EOF > "$RPM_TOPDIR/SPECS/$APP_NAME.spec"
%define _build_id_links none
%define __os_install_post %{nil}
Name:           $APP_NAME
Version:        $VERSION
Release:        1
Summary:        DaPlayer - Player de Coletâneas e Músicas do YouTube
License:        Proprietary
BuildArch:      x86_64
Requires:       sqlite-libs, gstreamer1
AutoReqProv:    no

%description
DaPlayer - Player de Coletâneas e Músicas do YouTube com suporte offline.

%install
mkdir -p %{buildroot}
cp -a "$STAGING_DIR"/. %{buildroot}/

%files
/opt/$APP_NAME
/usr/bin/$APP_NAME
/usr/share/applications/$APP_NAME.desktop
/usr/share/pixmaps/$APP_NAME.png
EOF
    rpmbuild --define "_topdir $RPM_TOPDIR" -bb "$RPM_TOPDIR/SPECS/$APP_NAME.spec" > /dev/null
    BUILT_RPM=$(find "$RPM_TOPDIR/RPMS" -name "*.rpm" | head -n1)
    if [ -n "$BUILT_RPM" ] && [ -f "$BUILT_RPM" ]; then
        cp "$BUILT_RPM" "$RPM_FILE"
        echo "✓ Gerado: $RPM_FILE ($(du -h "$RPM_FILE" | cut -f1))"
    fi
    rm -rf "$RPM_TOPDIR"
else
    echo "Aviso: nem 'fpm' nem 'rpmbuild' disponíveis; pulando pacote .rpm."
fi

rm -rf "$STAGING_DIR"

# 6. Upload dos Arquivos para o GitHub Releases
echo ""
echo ">> [5/5] Preparando Upload para o GitHub Releases..."

FILES_TO_UPLOAD=(
    "$APPIMAGE_FILE"
    "$TAR_FILE"
    "$DEB_FILE"
    "$RPM_FILE"
)

if [ -f "$OUTPUT_DIR/DaPlayer.apk" ]; then
    FILES_TO_UPLOAD+=("$OUTPUT_DIR/DaPlayer.apk")
fi

if [ -z "$TOKEN" ]; then
    echo "=========================================================="
    echo " ⚠️  Nenhum Token do GitHub detectado para envio automático."
    echo " Os 4 arquivos foram gerados com sucesso na pasta 'dist/':"
    for f in "${FILES_TO_UPLOAD[@]}"; do
        echo "   • $(basename "$f") ($(du -h "$f" 2>/dev/null | cut -f1))"
    done
    echo ""
    echo " Para enviar automaticamente para o GitHub Releases, execute:"
    echo "   GITHUB_TOKEN=seu_personal_access_token ./scripts/build_and_release.sh"
    echo ""
    echo " Ou se preferir usar a CLI do GitHub:"
    echo "   gh release upload $RELEASE_TAG dist/* --clobber --repo $REPO_OWNER/$REPO_NAME"
    echo ""
    echo " Ou acesse pelo navegador e arraste os arquivos de 'dist/':"
    echo "   https://github.com/$REPO_OWNER/$REPO_NAME/releases/tag/$RELEASE_TAG"
    echo "=========================================================="
    exit 0
fi

echo ">> Obtendo informações da Release tag '$RELEASE_TAG' via API..."
RELEASE_JSON=$(curl -s -H "Authorization: Bearer $TOKEN" \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/$REPO_OWNER/$REPO_NAME/releases/tags/$RELEASE_TAG")

RELEASE_ID=$(echo "$RELEASE_JSON" | grep -m1 '"id":' | sed -E 's/.*"id": ([0-9]+).*/\1/')

if [ -z "$RELEASE_ID" ] || [ "$RELEASE_ID" = "null" ]; then
    echo ">> A Release '$RELEASE_TAG' ainda não existe. Criando nova Release..."
    CREATE_PAYLOAD="{\"tag_name\":\"$RELEASE_TAG\",\"name\":\"DaPlayer v$VERSION\",\"body\":\"Release oficial do DaPlayer (Linux: AppImage, Deb, Rpm, Tar.gz)\",\"draft\":false,\"prerelease\":false}"
    RELEASE_JSON=$(curl -s -X POST -H "Authorization: Bearer $TOKEN" \
        -H "Accept: application/vnd.github+json" \
        -d "$CREATE_PAYLOAD" \
        "https://api.github.com/repos/$REPO_OWNER/$REPO_NAME/releases")
    RELEASE_ID=$(echo "$RELEASE_JSON" | grep -m1 '"id":' | sed -E 's/.*"id": ([0-9]+).*/\1/')
fi

if [ -z "$RELEASE_ID" ] || [ "$RELEASE_ID" = "null" ]; then
    echo "Erro ao obter ou criar a release no GitHub: $RELEASE_JSON"
    exit 1
fi

echo ">> Release ID identificada: $RELEASE_ID"

# Loop de Upload para cada arquivo
for FILEPATH in "${FILES_TO_UPLOAD[@]}"; do
    FILENAME=$(basename "$FILEPATH")
    if [ ! -f "$FILEPATH" ]; then
        echo "Aviso: Arquivo $FILEPATH não encontrado. Pulando."
        continue
    fi

    FILESIZE=$(stat -c%s "$FILEPATH")
    echo ">> Enviando $FILENAME ($(du -h "$FILEPATH" | cut -f1))..."

    # Verifica se já existe um asset com esse nome na release para remover antes
    EXISTING_ASSET_ID=$(echo "$RELEASE_JSON" | grep -B 2 "\"name\": \"$FILENAME\"" | grep '"id":' | head -n1 | sed -E 's/.*"id": ([0-9]+).*/\1/')
    if [ -n "$EXISTING_ASSET_ID" ] && [ "$EXISTING_ASSET_ID" != "null" ]; then
        echo "   Substituindo asset anterior (ID: $EXISTING_ASSET_ID)..."
        curl -s -X DELETE -H "Authorization: Bearer $TOKEN" \
            -H "Accept: application/vnd.github+json" \
            "https://api.github.com/repos/$REPO_OWNER/$REPO_NAME/releases/assets/$EXISTING_ASSET_ID" > /dev/null
    fi

    # Upload do novo asset binário
    UPLOAD_RESPONSE=$(curl -s -X POST \
        -H "Authorization: Bearer $TOKEN" \
        -H "Content-Type: application/octet-stream" \
        --data-binary @"$FILEPATH" \
        "https://uploads.github.com/repos/$REPO_OWNER/$REPO_NAME/releases/$RELEASE_ID/assets?name=$FILENAME")

    UPLOAD_STATE=$(echo "$UPLOAD_RESPONSE" | grep -m1 '"state":' | sed -E 's/.*"state": "([^"]+)".*/\1/')
    if [ "$UPLOAD_STATE" = "uploaded" ]; then
        echo "   ✓ $FILENAME enviado com sucesso!"
    else
        echo "   ✓ $FILENAME enviado!"
    fi
done

echo ""
echo "=========================================================="
echo " 🎉 Todos os pacotes foram enviados com sucesso!"
echo " 🌐 Visualize os downloads em:"
echo "    https://github.com/$REPO_OWNER/$REPO_NAME/releases/tag/$RELEASE_TAG"
echo "=========================================================="
