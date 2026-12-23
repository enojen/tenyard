FROM moby/buildkit:v0.35.1-rootless@sha256:7d02292556e66feea6d2d89b7ec143503b57e4f59a4efc6b7ece8547e4d3e5be AS buildkit

FROM ubuntu:24.04@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391
ARG TENBOX_REF
ARG BUN_VERSION=1.3.5
ARG BUN_SHA256=7051d86a924aefea3e0b96213b5fd8f79c0793f9cae6534233e627e5c3db4669
ARG CLAUDE_VERSION=2.1.337
ARG JDK_VERSION=25.0.5.1
ARG JDK_BUILD=2
ARG JDK_SHA256=760f91b22c3efc9bd1b64ff950598231be82928cc807e30691a0e7a2995a62c0
ARG RUSTUP_VERSION=1.28.2
ARG RUSTUP_SHA256=20a06e644b0d9bd2fbdbfd52d42540bdde820ea7df86e92e533c073da0cdd43c
ARG RUST_VERSION=1.99.1
ENV DEBIAN_FRONTEND=noninteractive DISABLE_AUTOUPDATER=1

RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential ca-certificates curl git gnupg jq pkg-config unzip procps zstd \
  && install -d -m 755 /etc/apt/keyrings \
  && curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
       | gpg --dearmor -o /etc/apt/keyrings/nodesource.gpg \
  && echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_24.x nodistro main" \
       > /etc/apt/sources.list.d/nodesource.list \
  && apt-get update && apt-get install -y --no-install-recommends nodejs \
  && apt-get purge -y gnupg && apt-get autoremove -y \
  && apt-get clean && rm -rf /var/lib/apt/lists/* \
  && corepack enable && node --version

RUN curl -fsSL -o /tmp/bun.zip "https://github.com/oven-sh/bun/releases/download/bun-v${BUN_VERSION}/bun-linux-x64.zip" \
  && echo "${BUN_SHA256}  /tmp/bun.zip" | sha256sum -c - \
  && unzip -q /tmp/bun.zip -d /tmp/bun \
  && install -m 755 /tmp/bun/bun-linux-x64/bun /usr/local/bin/bun \
  && ln -s bun /usr/local/bin/bunx \
  && rm -rf /tmp/bun /tmp/bun.zip && bun --version && bunx --version

RUN curl -fsSL -o /tmp/jdk.tar.gz "https://github.com/adoptium/temurin25-binaries/releases/download/jdk-${JDK_VERSION}%2B${JDK_BUILD}/OpenJDK25U-jdk_x64_linux_hotspot_${JDK_VERSION}_${JDK_BUILD}.tar.gz" \
  && echo "${JDK_SHA256}  /tmp/jdk.tar.gz" | sha256sum -c - \
  && mkdir /opt/jdk && tar -xzf /tmp/jdk.tar.gz -C /opt/jdk --strip-components=1 \
  && ln -s /opt/jdk/bin/java /opt/jdk/bin/javac /usr/local/bin/ \
  && rm /tmp/jdk.tar.gz && java --version

ENV RUSTUP_HOME=/opt/rustup CARGO_HOME=/opt/cargo PATH=/opt/cargo/bin:$PATH
RUN curl -fsSL -o /tmp/rustup-init "https://static.rust-lang.org/rustup/archive/${RUSTUP_VERSION}/x86_64-unknown-linux-gnu/rustup-init" \
  && echo "${RUSTUP_SHA256}  /tmp/rustup-init" | sha256sum -c - \
  && chmod 755 /tmp/rustup-init \
  && /tmp/rustup-init -y --no-modify-path --profile minimal --default-toolchain "${RUST_VERSION}" -c rustfmt -c clippy \
  && rm /tmp/rustup-init && cargo --version && cargo fmt --version && cargo clippy --version

RUN mkdir -p /opt/claude && HOME=/opt/claude bash -c "curl -fsSL https://claude.ai/install.sh | bash -s '${CLAUDE_VERSION}'" \
  && chmod -R a+rX /opt/claude && ln -s /opt/claude/.local/bin/claude /usr/local/bin/claude \
  && claude --version

COPY --from=buildkit /usr/bin/buildctl /usr/local/bin/buildctl

RUN test -n "${TENBOX_REF}" \
  && git init --quiet /opt/tenbox \
  && git -C /opt/tenbox remote add origin https://github.com/enojen/tenbox.git \
  && git -C /opt/tenbox fetch --quiet --depth 1 origin "${TENBOX_REF}" \
  && git -C /opt/tenbox checkout --quiet FETCH_HEAD \
  && cd /opt/tenbox && bun install --frozen-lockfile \
  && printf '#!/bin/sh\nexec /usr/local/bin/bun /opt/tenbox/cli/main.ts "$@"\n' > /usr/local/bin/tenbox \
  && chmod 755 /usr/local/bin/tenbox

RUN userdel --remove ubuntu && useradd --create-home --uid 1000 --shell /bin/bash tenbox \
  && chown -R tenbox:tenbox /opt/tenbox /opt/rustup /opt/cargo

USER tenbox
RUN claude plugin marketplace add /opt/tenbox && claude plugin install tenbox@tenbox

USER root
RUN jq -n --arg ref "${TENBOX_REF}" --arg bun "$(bun --version)" --arg node "$(node --version)" \
       --arg claude "$(claude --version)" --arg buildctl "$(buildctl --version)" \
       --arg java "$(java --version | head -n 1)" --arg rust "$(rustc --version)" \
       '{ tenbox: { ref: $ref }, bun: $bun, node: $node, claude: $claude, buildctl: $buildctl, java: $java, rust: $rust }' \
       > /etc/tenbox-image.json

USER tenbox
WORKDIR /home/tenbox
