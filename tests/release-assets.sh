#!/bin/sh
set -eu
unset CDPATH

repo=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
cd "$repo"
script_dir=$repo/scripts
. ./scripts/lock.sh
version=$(lock_field llvm-project version)
mkdir -p .work/tmp
scratch=$(mktemp -d "$repo/.work/tmp/release-assets.XXXXXX")
trap 'rm -rf -- "$scratch"' EXIT

expect_rejection() {
    if message=$(TARGET=$target STATE_DIR=$state sh scripts/verify-release.sh "$out" 2>&1); then
        printf '%s\n' "$target unexpectedly accepted invalid release assets" >&2
        exit 1
    fi
    case "$message" in
        *"$1"*) ;;
        *) printf '%s\n' "$message" >&2; exit 1 ;;
    esac
}

for arch in x86_64 aarch64; do
    target=$arch-unknown-linux-musl
    state=$scratch/$arch
    out=$state/release
    legacy=clang+llvm-$version-$arch-linux-musl
    standard=llvm-$version-$target
    manifest=$out/$standard.manifest.json
    mkdir -p "$state/dist"
    printf '%s\n' 'runtime toolchain fixture' > "$state/dist/$legacy.tar.xz"
    printf '%s\n' 'development toolchain fixture' > "$state/dist/$legacy-dev.tar.xz"
    TARGET=$target STATE_DIR=$state sh scripts/package.sh "$out"
    TARGET=$target STATE_DIR=$state sh scripts/verify-release.sh "$out"

    printf '%s\n' 'different package contents' > "$out/$legacy.tar.xz"
    expect_rejection "$legacy.tar.xz differs from the validated"
    cp "$state/dist/$legacy.tar.xz" "$out/$legacy.tar.xz"

    for edit in '.sha256 = ("0" * 64)' '.size += 1'; do
        cp "$manifest" "$state/original.json"
        jaq "$edit" "$state/original.json" > "$manifest"
        expect_rejection "$standard.manifest.json does not describe $standard"
        mv "$state/original.json" "$manifest"
    done

    jaq '.sources_lock_sha256 = "stale"' "$manifest" > "$state/stale.json"
    mv "$state/stale.json" "$manifest"
    expect_rejection "$standard.manifest.json does not describe $standard"
done

target=aarch64-apple-darwin
state=$scratch/darwin
out=$state/release
name=llvm-$version-$target
mkdir -p "$state/dist"
printf '%s\n' 'Darwin compiler fixture' > "$state/dist/$name.tar.xz"
printf '%s\n' 'Darwin development fixture' > "$state/dist/$name-dev.tar.xz"
printf '%s\n' 27.2 > "$state/sdk-version"
printf '%s\n' 13.0 > "$state/deployment-target"
TARGET=$target STATE_DIR=$state sh scripts/package.sh "$out"
TARGET=$target STATE_DIR=$state sh scripts/verify-release.sh "$out"
manifest=$out/$name.manifest.json
jaq '.sdk_version = "wrong"' "$manifest" > "$state/bad.json"
mv "$state/bad.json" "$manifest"
expect_rejection "$name.manifest.json does not describe $name"
