FROM moby/buildkit:v0.35.1-rootless@sha256:7d02292556e66feea6d2d89b7ec143503b57e4f59a4efc6b7ece8547e4d3e5be AS buildkit

FROM ubuntu:24.04@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391
ARG TENBOX_REF
ARG BUN_VERSION=1.3.5
ARG BUN_SHA256=7051d86a924aefea3e0b96213b5fd8f79c0793f9cae6534233e627e5c3db4669
ARG CLAUDE_VERSION=2.1.337
ENV DEBIAN_FRONTEND=noninteractive DISABLE_AUTOUPDATER=1

RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl git gnupg jq unzip procps zstd \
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
  && chown -R tenbox:tenbox /opt/tenbox

USER tenbox
RUN claude plugin marketplace add /opt/tenbox && claude plugin install tenbox@tenbox

USER root
RUN jq -n --arg ref "${TENBOX_REF}" --arg bun "$(bun --version)" --arg node "$(node --version)" \
       --arg claude "$(claude --version)" --arg buildctl "$(buildctl --version)" \
       '{ tenbox: { ref: $ref }, bun: $bun, node: $node, claude: $claude, buildctl: $buildctl }' \
       > /etc/tenbox-image.json

USER tenbox
WORKDIR /home/tenbox
