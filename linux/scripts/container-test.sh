#!/usr/bin/env bash
# Everything CI checks plus the parts CI can't see: builds the .deb, installs
# it on a clean Ubuntu and dictates through it on sway, KWin and Mutter.
# Needs only Docker. PLATFORM=linux/amd64 (or linux/arm64) picks the CPU.
set -euo pipefail
cd "$(dirname "$0")/.."
platform=${PLATFORM:-linux/$(docker version -f '{{.Server.Arch}}')}
tag=${platform#linux/}
run() { docker run --rm --platform "$platform" "$@"; }

docker build --platform "$platform" --target build -t "parla-build:$tag" .
docker build --platform "$platform" --target run -t "parla-run:$tag" .

# GGML_NATIVE=OFF keeps the build machine's CPU features out of the package.
run -v "$PWD/..:/src:ro" -v "parla-target-$tag:/target" -v "parla-registry-$tag:/opt/cargo/registry" \
    -w /src/linux -e CARGO_TARGET_DIR=/target -e GGML_NATIVE=OFF -e CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-3}" \
    "parla-build:$tag" bash -euxc '
        cargo fmt --check
        cargo clippy --workspace --all-targets --locked -- -D warnings
        cargo test --workspace --locked
        cargo build --workspace --release --locked
        rm -rf /target/debian
        cargo deb -p parlad --locked --no-build'

# kwin_wayland carries the sys_resource file capability and won't exec without it.
run --cap-add SYS_RESOURCE -v "$PWD/scripts/e2e.sh:/e2e.sh:ro" -v "parla-target-$tag:/target:ro" -v "parla-models:/models" \
    "parla-run:$tag" bash -euxc '
        apt-get update
        apt-get install -y /target/debian/parla_*.deb
        chown tester /models
        # Mutter waits several seconds on a missing system bus before starting.
        mkdir -p /run/dbus && dbus-daemon --system --fork
        exec runuser -u tester -- env XDG_DATA_HOME=/models bash -euxc "
            test -s /models/parla/models/ggml-tiny.en.bin || parlad fetch-model tiny.en
            test -s /models/jfk.wav || curl -fsSLo /models/jfk.wav \
                https://raw.githubusercontent.com/ggml-org/whisper.cpp/v1.7.6/samples/jfk.wav
            for compositor in sway kwin mutter; do
                PARLA_COMPOSITOR=\$compositor /e2e.sh /usr/bin/parlad /usr/bin/parlactl \
                    /models/parla/models/ggml-tiny.en.bin /models/jfk.wav
            done"'
echo "container-test: all checks passed on $platform"
