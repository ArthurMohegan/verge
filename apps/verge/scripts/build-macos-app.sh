#!/bin/sh
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app_dir=$(CDPATH= cd -- "$script_dir/.." && pwd)
repo_dir=$(CDPATH= cd -- "$app_dir/../.." && pwd)
dist_dir=${VERGE_DIST_DIR:-"$repo_dir/dist"}
target_arch=$(uname -m)
case "$target_arch" in
    arm64)
        rust_target=aarch64-apple-darwin
        tap_platform=darwin-arm64
        default_deployment_target=15.0
        ;;
    x86_64)
        rust_target=x86_64-apple-darwin
        tap_platform=darwin-amd64
        default_deployment_target=13.0
        ;;
    *)
        echo "macOS packaging supports arm64 and x86_64 only; found $target_arch" >&2
        exit 1
        ;;
esac
deployment_target=${VERGE_MACOS_DEPLOYMENT_TARGET:-$default_deployment_target}
export MACOSX_DEPLOYMENT_TARGET="$deployment_target"

core_flavor=${VERGE_CORE_FLAVOR:-standard}
case "$core_flavor" in
    standard)
        manifest="$repo_dir/assets/mihomo/manifest.json"
        mihomo_cache_dir="$repo_dir/.cache/mihomo"
        artifact_suffix=""
        ;;
    smart)
        manifest="$repo_dir/assets/mihomo-smart/manifest.json"
        mihomo_cache_dir="$repo_dir/.cache/mihomo-smart"
        artifact_suffix="-smart"
        ;;
    *)
        echo "VERGE_CORE_FLAVOR must be standard or smart; found $core_flavor" >&2
        exit 1
        ;;
esac

case "$dist_dir" in
    /*) ;;
    *) echo "VERGE_DIST_DIR must be an absolute path" >&2; exit 1 ;;
esac

if [ "$core_flavor" = "standard" ]; then
    python3 "$repo_dir/scripts/mihomo-release.py" check
fi
mihomo_bin=$(VERGE_MIHOMO_MANIFEST="$manifest" VERGE_MIHOMO_CACHE_DIR="$mihomo_cache_dir" "$repo_dir/scripts/ensure-mihomo.sh")
python3 "$repo_dir/scripts/tap-release.py" check
tapd_bin=$("$repo_dir/scripts/ensure-tapd.sh" --platform "$tap_platform")

expected=$(/usr/bin/plutil -extract "targets.$rust_target.executable_sha256" raw "$manifest")
actual=$(/usr/bin/shasum -a 256 "$mihomo_bin" | /usr/bin/awk '{print $1}')
if [ "$actual" != "$expected" ]; then
    echo "Mihomo executable SHA-256 does not match the pinned manifest" >&2
    exit 1
fi

rust_toolchain=$("$repo_dir/scripts/rust-toolchain.sh")
if [ -n "$rust_toolchain" ]; then
    export RUSTUP_TOOLCHAIN="$rust_toolchain"
fi

VERGE_BUILD_CHANNEL=stable VERGE_CORE_FLAVOR="$core_flavor" cargo build --manifest-path "$repo_dir/Cargo.toml" -p verge --bin verge-gpui --release --locked
cargo build --manifest-path "$repo_dir/Cargo.toml" -p verge-helper --release --locked
# Resolve Cargo's actual output directory, including CARGO_TARGET_DIR overrides.
target_dir=$(cargo metadata --manifest-path "$repo_dir/Cargo.toml" --no-deps --format-version 1 | python3 -c 'import json, sys; print(json.load(sys.stdin)["target_directory"])')

bundle="$dist_dir/Verge.app"
contents="$bundle/Contents"
/bin/mkdir -p "$dist_dir"
/bin/rm -rf "$bundle"
/bin/mkdir -p "$contents/MacOS" "$contents/Resources/bin" "$contents/Resources/helper"
/bin/cp "$target_dir/release/verge-gpui" "$contents/MacOS/verge-gpui"
/bin/cp "$mihomo_bin" "$contents/Resources/bin/verge-mihomo"
/bin/cp "$target_dir/release/verge-helper" "$contents/Resources/helper/verge-helper"
/bin/cp "$repo_dir/assets/icons/icon.icns" "$contents/Resources/AppIcon.icns"
/bin/chmod 755 "$contents/MacOS/verge-gpui" "$contents/Resources/bin/verge-mihomo"
/bin/chmod 755 "$contents/Resources/helper/verge-helper"
/bin/cp "$manifest" "$contents/Resources/mihomo-manifest.json"
/bin/cp "$repo_dir/THIRD_PARTY_NOTICES.md" "$contents/Resources/THIRD_PARTY_NOTICES.md"
/bin/cp "$repo_dir/LICENSE" "$contents/Resources/LICENSE"
if [ -n "$tapd_bin" ]; then
    /bin/cp "$tapd_bin" "$contents/Resources/bin/verge-tapd"
    /bin/chmod 755 "$contents/Resources/bin/verge-tapd"
    if [ -f "$repo_dir/assets/tap/manifest.json" ]; then
        /bin/cp "$repo_dir/assets/tap/manifest.json" "$contents/Resources/tap-manifest.json"
    fi
fi
/bin/cp "$app_dir/macos/Info.plist" "$contents/Info.plist"
# Cargo.toml is the source of truth for the version; write it into Info.plist for in-app updates.
version=$(/usr/bin/sed -n 's/^version = "\(.*\)"/\1/p' "$app_dir/Cargo.toml" | /usr/bin/head -1)
python3 "$repo_dir/scripts/set-bundle-version.py" "$contents/Info.plist" "$version"
/usr/libexec/PlistBuddy -c "Set :LSMinimumSystemVersion $deployment_target" "$contents/Info.plist"

signing_identity=${VERGE_CODESIGN_IDENTITY:--}
# Strip only the bundled Rust binaries; preserve Cargo outputs for profiling.
/usr/bin/strip -x "$contents/MacOS/verge-gpui" "$contents/Resources/helper/verge-helper"
# Sign inside out. Keep verge-mihomo's upstream signature so its pinned SHA-256 stays valid.
if [ -f "$contents/Resources/bin/verge-tapd" ]; then
    /usr/bin/codesign --force --options runtime --sign "$signing_identity" "$contents/Resources/bin/verge-tapd"
fi
/usr/bin/codesign --force --options runtime --sign "$signing_identity" "$contents/Resources/helper/verge-helper"
# Signing changes the binary; record the digest of the final helper that will be installed.
/usr/bin/shasum -a 256 "$contents/Resources/helper/verge-helper" | /usr/bin/awk '{print $1}' > "$contents/Resources/helper/verge-helper.sha256"
/usr/bin/codesign --force --options runtime --sign "$signing_identity" "$bundle"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$bundle"

bundle_min=$(/usr/bin/plutil -extract LSMinimumSystemVersion raw "$contents/Info.plist")
if [ "$bundle_min" != "$deployment_target" ]; then
    echo "Unexpected application minimum macOS version: $bundle_min" >&2
    exit 1
fi
for binary in "$contents/MacOS/verge-gpui" "$contents/Resources/helper/verge-helper"; do
    archs=$(/usr/bin/lipo -archs "$binary")
    if [ "$archs" != "$target_arch" ]; then
        echo "Unexpected architecture for $binary: $archs" >&2
        exit 1
    fi
    minimum=$(xcrun vtool -show-build "$binary" | /usr/bin/awk '/ minos / { print $2; exit }')
    if [ "$minimum" != "$deployment_target" ]; then
        echo "Unsupported deployment target for $binary: ${minimum:-unknown}" >&2
        exit 1
    fi
done
for binary in "$contents/Resources/bin/verge-mihomo" "$contents/Resources/bin/verge-tapd"; do
    [ -f "$binary" ] || continue
    archs=$(/usr/bin/lipo -archs "$binary")
    if [ "$archs" != "$target_arch" ]; then
        echo "Unexpected architecture for $binary: $archs" >&2
        exit 1
    fi
    minimum=$(xcrun vtool -show-build "$binary" | /usr/bin/awk '/ minos / { print $2; exit }')
    if [ -z "$minimum" ] || ! /usr/bin/awk -v min="$minimum" -v target="$deployment_target" 'BEGIN { exit !(min + 0 <= target + 0) }'; then
        echo "Unsupported deployment target for $binary: ${minimum:-unknown}" >&2
        exit 1
    fi
done

actual=$(/usr/bin/shasum -a 256 "$contents/Resources/bin/verge-mihomo" | /usr/bin/awk '{print $1}')
if [ "$actual" != "$expected" ]; then
    echo "Bundled Mihomo no longer matches the pinned manifest" >&2
    exit 1
fi

archive_name="Verge-macos-$target_arch$artifact_suffix"
archive="$dist_dir/$archive_name.zip"
/bin/rm -f "$archive"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$bundle" "$archive"
(cd "$dist_dir" && /usr/bin/shasum -a 256 "$archive_name.zip" > "$archive_name.zip.sha256")

echo "$bundle"
echo "$archive"
VERGE_DIST_DIR="$dist_dir" VERGE_ARCH_TAG="$target_arch" VERGE_ARTIFACT_SUFFIX="$artifact_suffix" "$repo_dir/scripts/build-dmg.sh"
