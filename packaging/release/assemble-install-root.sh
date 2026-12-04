#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: assemble-install-root.sh --dest DESTDIR [options]

Options:
  --prefix PREFIX             Install prefix inside the package root (/usr or /app). Default: /usr
  --license-subdir NAME       Directory name under share/licenses. Default: swifty-notes-gtk
  --repo-slug OWNER/REPO      GitHub slug used for generated screenshot URLs.
  --repo-ref REF              Git ref used for generated screenshot URLs. Default: master
  --version VERSION           Version written into package metadata. Default: VERSION file at repo root.
  --build-date YYYY-MM-DD     Release date written into metainfo. Default: current UTC date.
  --screenshot-url URL        Override the primary AppStream screenshot URL. Additional screenshots use the same directory.
EOF
}

version=""
dest=""
prefix="/usr"
license_subdir="swifty-notes-gtk"
repo_slug="makoni/swifty-notes-gtk"
repo_ref="master"
build_date="$(date -u +%F)"
screenshot_url=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --version)
            version="$2"
            shift 2
            ;;
        --dest)
            dest="$2"
            shift 2
            ;;
        --prefix)
            prefix="$2"
            shift 2
            ;;
        --license-subdir)
            license_subdir="$2"
            shift 2
            ;;
        --repo-slug)
            repo_slug="$2"
            shift 2
            ;;
        --repo-ref)
            repo_ref="$2"
            shift 2
            ;;
        --build-date)
            build_date="$2"
            shift 2
            ;;
        --screenshot-url)
            screenshot_url="$2"
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            echo "Unknown argument: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

if [ -z "$dest" ]; then
    usage >&2
    exit 1
fi

case "$prefix" in
    /usr|/app)
        ;;
    *)
        echo "Unsupported prefix: $prefix" >&2
        exit 1
        ;;
esac

if [ -z "$screenshot_url" ]; then
    screenshot_url="https://raw.githubusercontent.com/${repo_slug}/${repo_ref}/data/screenshots/main-window.png"
fi
screenshot_main_url="$screenshot_url"
screenshot_base_url="${screenshot_main_url%/*}"
screenshot_editor_url="${screenshot_base_url}/markdown-preview.png"
screenshot_cli_url="${screenshot_base_url}/cli-workflow.png"

script_dir="$(cd "$(dirname "$0")" && pwd)"
source "${script_dir}/version.sh"
repo_root="$(release_repo_root)"
version="$(resolve_release_version "$version")"
cd "$repo_root"

# The math engine is Rust and links into the app; build it first.
math_bridge_prefix="${repo_root}/build/ratex-bridge"
bash scripts/build-ratex-bridge.sh

# The default build system (Swift Build). Swift 6.4.0 could not link a
# static Foundation with it, so this used `--build-system native` until
# 6.4.3, which links it and calls native deprecated. Swift Build names the
# resource bundle `.bundle` where native named it `.resources`.
static_build=(swift build -c release --static-swift-stdlib)
"${static_build[@]}"
build_dir="$("${static_build[@]}" --show-bin-path)"
binary_path="${build_dir}/swiftynotes"
resources_dir="${build_dir}/swifty-notes-gtk_SwiftyNotes.bundle"

if [ ! -x "$binary_path" ]; then
    echo "Missing release binary at ${binary_path}" >&2
    exit 1
fi

if [ ! -d "$resources_dir" ]; then
    echo "Missing SwiftPM resources bundle at ${resources_dir}" >&2
    exit 1
fi

# The desktop entry and AppStream metainfo ship with translations merged in
# from po/, so render them before installing rather than copying the English
# templates.
bash scripts/render-metadata.sh >/dev/null
generated_desktop="data/generated/me.spaceinbox.swiftynotes.desktop"
generated_metainfo="data/generated/me.spaceinbox.swiftynotes.metainfo.xml.in"
for generated in "$generated_desktop" "$generated_metainfo"; do
    if [ ! -f "$generated" ]; then
        echo "Missing ${generated} — scripts/render-metadata.sh did not produce it" >&2
        exit 1
    fi
done

libexec_dir="${prefix}/libexec/swifty-notes"
bin_dir="${prefix}/bin"
applications_dir="${prefix}/share/applications"
icon_dir="${prefix}/share/icons/hicolor/scalable/apps"
metainfo_dir="${prefix}/share/metainfo"
license_dir="${prefix}/share/licenses/${license_subdir}"

rm -rf "$dest"
mkdir -p \
    "${dest}${libexec_dir}" \
    "${dest}${bin_dir}" \
    "${dest}${applications_dir}" \
    "${dest}${icon_dir}" \
    "${dest}${metainfo_dir}" \
    "${dest}${license_dir}"

install -Dm755 "$binary_path" "${dest}${libexec_dir}/swiftynotes"
cp -R "$resources_dir" "${dest}${libexec_dir}/"
install -Dm644 "$generated_desktop" "${dest}${applications_dir}/me.spaceinbox.swiftynotes.desktop"
install -Dm644 data/me.spaceinbox.swiftynotes.svg "${dest}${icon_dir}/me.spaceinbox.swiftynotes.svg"
install -Dm644 LICENSE "${dest}${license_dir}/LICENSE"
mkdir -p "${dest}${license_dir}/ratex"
install -m644 "${math_bridge_prefix}"/share/licenses/* "${dest}${license_dir}/ratex/"

cat > "${dest}${bin_dir}/swiftynotes" <<EOF
#!/bin/sh
set -eu
: "\${SWIFTY_NOTES_VERSION:=${version}}"
: "\${SWIFTY_NOTES_APP_ID:=me.spaceinbox.swiftynotes}"
root_prefix="\${SWIFTY_NOTES_ROOT_PREFIX:-\${SNAP:-}}"
exec "\${root_prefix}${libexec_dir}/swiftynotes" "\$@"
EOF
chmod 755 "${dest}${bin_dir}/swiftynotes"

sed \
    -e "s|@VERSION@|${version}|g" \
    -e "s|@DATE@|${build_date}|g" \
    -e "s|@SCREENSHOT_MAIN_URL@|${screenshot_main_url}|g" \
    -e "s|@SCREENSHOT_EDITOR_URL@|${screenshot_editor_url}|g" \
    -e "s|@SCREENSHOT_CLI_URL@|${screenshot_cli_url}|g" \
    "$generated_metainfo" \
    > "${dest}${metainfo_dir}/me.spaceinbox.swiftynotes.metainfo.xml"

if command -v desktop-file-validate >/dev/null 2>&1; then
    desktop-file-validate "${dest}${applications_dir}/me.spaceinbox.swiftynotes.desktop"
fi

if command -v appstreamcli >/dev/null 2>&1; then
    appstreamcli validate --no-net --strict "${dest}${metainfo_dir}/me.spaceinbox.swiftynotes.metainfo.xml"
fi

validation_root="$(mktemp -d)"
cleanup() {
    rm -rf "$validation_root"
}
trap cleanup EXIT

mkdir -p \
    "${validation_root}/data" \
    "${validation_root}/config" \
    "${validation_root}/state"

SWIFTY_NOTES_ROOT_PREFIX="$dest" \
SWIFTY_NOTES_VERSION="$version" \
XDG_DATA_HOME="${validation_root}/data" \
XDG_CONFIG_HOME="${validation_root}/config" \
XDG_STATE_HOME="${validation_root}/state" \
    "${dest}${bin_dir}/swiftynotes" cli list >/dev/null
