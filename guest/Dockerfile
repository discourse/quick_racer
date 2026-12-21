# Toolchain for the guest: Rust from rust-toolchain.toml, the WASI SDK that compiles QuickJS-NG's C, and wasm-tools.
FROM rust:1.100.1-bookworm@sha256:e8e9a26557403bec5a37ba8b0c3f57ec0992f984ade7dee820071ab418a86b85
ARG TARGETARCH
RUN set -eux; \
    case "$TARGETARCH" in \
      arm64) arch=arm64-linux; sum=9f80f1cf1a9fcbcd205a9ac1f0a73b3e979b1f21a91838969429a4fd6401c76d; \
        tools=aarch64-linux; tools_sum=1646cc35fb7c740c466595608588ee82e98b09f46b3976c6c79340c942df5bda ;; \
      amd64) arch=x86_64-linux; sum=92848e3c1e3ba924d88489232ab916af7e7ff143ae9dd5f0e437ee0ba4e88d72; \
        tools=x86_64-linux; tools_sum=cd8f0476b2cf39b5ea938b1617cfd26b288323049ba623db111b49da718fd4a1 ;; \
      *) echo "unsupported architecture $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    curl -fsSL -o /tmp/wasi-sdk.tar.gz "https://github.com/WebAssembly/wasi-sdk/releases/download/wasi-sdk-35/wasi-sdk-35.0-$arch.tar.gz"; \
    echo "$sum  /tmp/wasi-sdk.tar.gz" | sha256sum -c -; \
    mkdir /opt/wasi-sdk; \
    tar -xzf /tmp/wasi-sdk.tar.gz -C /opt/wasi-sdk --strip-components=1; \
    rm /tmp/wasi-sdk.tar.gz; \
    curl -fsSL -o /tmp/wasm-tools.tar.gz "https://github.com/bytecodealliance/wasm-tools/releases/download/v1.264.0/wasm-tools-1.264.0-$tools.tar.gz"; \
    echo "$tools_sum  /tmp/wasm-tools.tar.gz" | sha256sum -c -; \
    tar -xzf /tmp/wasm-tools.tar.gz -C /usr/local/bin --strip-components=1 --wildcards '*/wasm-tools'; \
    rm /tmp/wasm-tools.tar.gz
COPY rust-toolchain.toml /toolchain/rust-toolchain.toml
RUN cd /toolchain && rustup show active-toolchain || rustup toolchain install
ENV WASI_SDK=/opt/wasi-sdk \
    CARGO_TARGET_DIR=/target
WORKDIR /src
