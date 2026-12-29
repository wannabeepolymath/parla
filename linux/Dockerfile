# Used by scripts/container-test.sh. `build` has the toolchain; `run` is a
# clean Ubuntu with only what a user's desktop would have, so installing the
# .deb there proves its declared dependencies are complete.
FROM ubuntu:24.04 AS build
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        build-essential ca-certificates clang cmake curl libclang-dev pkg-config \
        libasound2-dev libpipewire-0.3-dev libpulse-dev \
    && rm -rf /var/lib/apt/lists/*
ENV RUSTUP_HOME=/opt/rustup CARGO_HOME=/opt/cargo PATH=/opt/cargo/bin:$PATH
RUN curl -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal -c rustfmt,clippy \
    && cargo install cargo-deb --locked --version 3.8.0 \
    && rm -rf /opt/cargo/registry

FROM ubuntu:24.04 AS run
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        ca-certificates curl dbus kwin-wayland libglib2.0-bin mutter pipewire-bin \
        pipewire-pulse python3 python3-dbus sway wayland-utils wireplumber \
        xdg-desktop-portal xdg-desktop-portal-gnome python3-gi gir1.2-gtk-3.0 fonts-dejavu-core \
    && useradd -m tester
