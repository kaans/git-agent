# Dev container for git-agents (Zig CLI, git plumbing based).
FROM mcr.microsoft.com/devcontainers/base:ubuntu-24.04

ARG ZIG_VERSION=0.17.1
ARG ZIG_SHA256_X86_64=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a
ARG ZIG_SHA256_AARCH64=a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795
ARG TARGETARCH

# git: plumbing commands + bare repos for integration tests
# xz-utils: unpack the Zig tarball
# file, jq: inspect built binaries / JSON payloads while developing
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      git ca-certificates curl xz-utils file jq \
 && rm -rf /var/lib/apt/lists/*

# gh: GitHub CLI, for CI runs, releases and installing from GitHub. From
# GitHub's apt repository, as https://cli.github.com describes it.
RUN set -eux; \
    mkdir -p -m 755 /etc/apt/keyrings; \
    curl -fsSL -o /etc/apt/keyrings/githubcli-archive-keyring.gpg https://cli.github.com/packages/githubcli-archive-keyring.gpg; \
    chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg; \
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
      > /etc/apt/sources.list.d/github-cli.list; \
    apt-get update; \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends gh; \
    rm -rf /var/lib/apt/lists/*; \
    gh --version

RUN set -eux; \
    case "${TARGETARCH:-amd64}" in \
      amd64) ZARCH=x86_64;  ZSUM="${ZIG_SHA256_X86_64}" ;; \
      arm64) ZARCH=aarch64; ZSUM="${ZIG_SHA256_AARCH64}" ;; \
      *) echo "unsupported arch: ${TARGETARCH}"; exit 1 ;; \
    esac; \
    NAME="zig-${ZARCH}-linux-${ZIG_VERSION}"; \
    curl -fsSL -o /tmp/zig.tar.xz "https://ziglang.org/download/${ZIG_VERSION}/${NAME}.tar.xz"; \
    echo "${ZSUM}  /tmp/zig.tar.xz" | sha256sum -c -; \
    mkdir -p /opt/zig; \
    tar -xJf /tmp/zig.tar.xz -C /opt/zig --strip-components=1; \
    rm /tmp/zig.tar.xz; \
    ln -s /opt/zig/zig /usr/local/bin/zig; \
    zig version

# git-native-issue: issue tracking stored in git (refs/issues/*), used as
# `git issue ...`. POSIX shell scripts, pinned release with checksum.
ARG GIT_ISSUE_VERSION=1.3.3
ARG GIT_ISSUE_SHA256=b4fb6f48e7aff280c624e93741f0337c3cdc8011fde37769602609a7aa7c9bf5
RUN set -eux; \
    NAME="git-native-issue-v${GIT_ISSUE_VERSION}"; \
    curl -fsSL -o /tmp/git-issue.tar.gz "https://github.com/remenoscodes/git-native-issue/releases/download/v${GIT_ISSUE_VERSION}/${NAME}.tar.gz"; \
    echo "${GIT_ISSUE_SHA256}  /tmp/git-issue.tar.gz" | sha256sum -c -; \
    mkdir -p /tmp/git-issue; \
    tar -xzf /tmp/git-issue.tar.gz -C /tmp/git-issue --strip-components=1; \
    (cd /tmp/git-issue && ./install.sh /usr/local); \
    rm -rf /tmp/git-issue /tmp/git-issue.tar.gz; \
    git issue version
