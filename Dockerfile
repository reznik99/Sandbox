FROM registry.fedoraproject.org/fedora:latest

# Use a Build Argument for the UID to match your host user
ARG USER_ID=1000
ARG GROUP_ID=1000

# Go and Node come from upstream tarballs below, not dnf: Fedora's `golang` is
# built with GOEXPERIMENT=nodwarf5, which breaks GOTOOLCHAIN=auto switching.
RUN dnf upgrade -y --refresh && \
    dnf install -y \
        # Build Tools
        gcc gcc-c++ make \
        # LazyVim config bind-mounted from host; plugins in named volumes.
        neovim fd-find \
        # Utilities
        openssh-clients git fzf lsd gnupg2 \
        openssl curl wget vim findutils procps-ng ripgrep \
        # Software PKCS#11 provider and diagnostic CLI
        softhsm opensc \
        # Caruso work: GitHub CLI, JSON wrangling, protoc compiler
        # (codegen plugins are installed via `go install` below).
        gh jq protobuf-compiler \
        # AI agent sandbox backend
        bubblewrap \
        && \
    dnf clean all && \
    rm -rf /var/cache/dnf

# Go — stock upstream toolchain (no LTS; latest stable patch). SHA-256 per go.dev/dl.
# linux-arm64 build: this branch targets Apple Silicon hosts.
ARG GO_VERSION=1.27.1
ARG GO_SHA256=3450b45a3f9ee8568792736a5c5e70a1f2e9b36c35a8f74958c03e51d7d92bec
RUN curl -fsSL "https://go.dev/dl/go${GO_VERSION}.linux-arm64.tar.gz" -o /tmp/go.tgz && \
    echo "${GO_SHA256}  /tmp/go.tgz" | sha256sum -c - && \
    tar -C /usr/local -xzf /tmp/go.tgz && \
    rm /tmp/go.tgz

# Node — v26 (Lithium) Active LTS. SHA-256 per nodejs.org/dist.
# linux-arm64 build: this branch targets Apple Silicon hosts.
ARG NODE_VERSION=26.13.0
ARG NODE_SHA256=406fe3fbde1c054adff8b297c16fdb5af6659db327c1ac8acd46b56ef1af9a92
RUN curl -fsSL "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-arm64.tar.xz" -o /tmp/node.tar.xz && \
    echo "${NODE_SHA256}  /tmp/node.tar.xz" | sha256sum -c - && \
    mkdir -p /usr/local/node && \
    tar -C /usr/local/node --strip-components=1 -xf /tmp/node.tar.xz && \
    rm /tmp/node.tar.xz

ENV PATH="/usr/local/go/bin:/usr/local/node/bin:${PATH}"

# Create group and user matching the host IDs
RUN groupadd -g $GROUP_ID sandbox && \
    useradd -u $USER_ID -g $GROUP_ID -m -s /bin/bash sandbox && \
    usermod -aG ods sandbox

# Ensure the sandbox user owns their home
COPY --chown=sandbox:sandbox bashrc /home/sandbox/.bashrc

USER sandbox
WORKDIR /home/sandbox

# Pre-create persistent state dirs so the named volume mount inherits
# correct ownership (sandbox:sandbox) on first run.
# Also redirect ~/.claude.json (which Claude writes at $HOME, outside
# ~/.claude/) into the same volume via a symlink. Claude uses
# open()/write()/close() (it keeps its own backups, doesn't atomic-rename),
# so the symlink survives writes.
# ~/.agents is symlinked into the Codex volume too — it stores shared agent
# skill content (read by Codex at ~/.agents/skills/) and we want it to live
# in the same persistent volume as Codex's own state.
#   .claude              — Claude Code auth/settings/memory  (sandbox-claude)
#   .codex                   — Codex CLI auth/config/sessions      (sandbox-codex)
#   .codex/agents            — shared agent skills, exposed as ~/.agents via symlink
#   .local/share/opencode    — OpenCode auth/data                  (sandbox-opencode-data)
#   .config/opencode         — OpenCode global config              (sandbox-opencode-config)
#   .local/share/nvim        — LazyVim plugins + compiled treesitter parsers  (sandbox-nvim-share)
#   .local/state/nvim        — undo history, shada, sessions, LSP logs        (sandbox-nvim-state)
RUN mkdir -p /home/sandbox/.claude \
             /home/sandbox/.codex/agents \
             /home/sandbox/.local/share/opencode \
             /home/sandbox/.config/opencode \
             /home/sandbox/.local/share/nvim \
             /home/sandbox/.local/state/nvim && \
    ln -s /home/sandbox/.claude/claude.json /home/sandbox/.claude.json && \
    ln -s /home/sandbox/.codex/agents       /home/sandbox/.agents

# Set Go paths inside the container
ENV GOPATH=/home/sandbox/go
ENV PATH=$PATH:$GOPATH/bin
# Ensure the Claude binary is in the PATH
ENV PATH="/home/sandbox/.local/bin:${PATH}"
# Redirect npm's global prefix to a user-writable path so `npm install -g`
# works without root. Binaries land in /home/sandbox/.local/bin (already in PATH).
ENV NPM_CONFIG_PREFIX=/home/sandbox/.local
# Enforce a 3-day cooldown on every npm install inside the sandbox — neutralises
# fast-burn supply-chain worms (Shai-Hulud, etc.) that get yanked within hours.
# Override per-command with `npm install --min-release-age=0 <pkg>` when needed.
ENV NPM_CONFIG_MIN_RELEASE_AGE=3
# Allow install scripts only for the AI agent packages.
RUN printf 'allow-scripts=@anthropic-ai/claude-code,@openai/codex,opencode-ai\n' > /home/sandbox/.npmrc

# Upgrade npm so min-release-age (npm >= 11.10) is honored by later installs.
# Fall back to 11.x if npm@latest requires a newer Node version.
RUN npm install -g npm@latest || npm install -g npm@11

# Let `go install` / go.mod fetch newer toolchains on demand, checksum-verified via GOSUMDB.
ENV GOTOOLCHAIN=auto

# Claude Code, Codex CLI, and OpenCode. State lives in separate volumes mounted
# only in sandbox-code. OpenCode stores provider credentials under
# ~/.local/share/opencode/auth.json and global config under ~/.config/opencode.
RUN npm install -g --allow-scripts=@anthropic-ai/claude-code,@openai/codex,opencode-ai \
        @anthropic-ai/claude-code @openai/codex opencode-ai

# Go-based LSPs, formatters, linter, debugger.
# `go install` has no min-release-age equivalent, but GOSUMDB (sum.golang.org)
# provides checksum verification by default. Versions are pinned to whatever
# was @latest at image build time — rebuild the image to update.
RUN go install golang.org/x/tools/gopls@latest && \
    go install mvdan.cc/gofumpt@latest && \
    go install golang.org/x/tools/cmd/goimports@latest && \
    go install github.com/go-delve/delve/cmd/dlv@latest && \
    go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@latest

# npm-based LSPs, formatters, linter, npm-check-updates. NPM_CONFIG_MIN_RELEASE_AGE=3 (set above)
# enforces a 3-day publish-age cooldown — npm resolves to the latest version
# that is at least 3 days old. Same cooldown applies on rebuild.
RUN npm install -g \
        typescript \
        @vtsls/language-server \
        prettier \
        eslint_d \
        vscode-langservers-extracted \
        npm-check-updates

# === Caruso work tooling ===
# Everything below is for the work environment (gh + AWS dev + protobuf codegen
# + Postman). Keep these in their own blocks so they're easy to revert and the
# layers cache independently of the personal-project tools above.

# Caruso Go toolchain: buf for proto workspace mgmt, protoc-gen-* for codegen,
# mockery for test mocks, golines/gci for formatting. protoc-gen-validate is
# pinned to v0.10.1 per Caruso convention — newer versions emit incompatible
# generated code. The rest float with the rebuild (same caveat as above re:
# `go install @latest` having no release-age cooldown).
RUN go install github.com/bufbuild/buf/cmd/buf@latest && \
    go install google.golang.org/protobuf/cmd/protoc-gen-go@latest && \
    go install google.golang.org/grpc/cmd/protoc-gen-go-grpc@latest && \
    go install github.com/envoyproxy/protoc-gen-validate@v0.10.1 && \
    go install github.com/vektra/mockery/v2@latest && \
    go install github.com/segmentio/golines@latest && \
    go install github.com/daixiang0/gci@latest

# Postman CLI — used by /postman-run-tests and /postman-run-integration-tests.
# Same 3-day cooldown as the npm block above.
RUN npm install -g postman-cli

CMD ["/bin/bash"]
