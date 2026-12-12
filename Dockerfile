FROM registry.fedoraproject.org/fedora:latest

# Use a Build Argument for the UID to match your host user
ARG USER_ID=1000
ARG GROUP_ID=1000

# Node comes from the upstream tarball below, not dnf: Fedora's nodejs packages
# lag upstream security releases by weeks.
RUN dnf upgrade -y --refresh && \
    dnf install -y \
        # Build Tools
        gcc gcc-c++ make \
        # Go toolchain (signed RPM; patch releases land within days of upstream)
        golang \
        # LazyVim config bind-mounted from host; plugins in named volumes.
        neovim fd-find \
        # Utilities
        openssh-clients git fzf lsd gnupg2 \
        openssl curl wget vim findutils procps-ng ripgrep \
        # Claude Code sandbox backend
        bubblewrap \
        && \
    dnf clean all && \
    rm -rf /var/cache/dnf

# Node — v26 (Lithium) Active LTS. SHA-256 per nodejs.org/dist.
ARG NODE_VERSION=26.13.0
ARG NODE_SHA256=d28a96af6c38596f6d9d97c0ee531c13d238d757742387d1928de822d959e997
RUN curl -fsSL "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-x64.tar.xz" -o /tmp/node.tar.xz && \
    echo "${NODE_SHA256}  /tmp/node.tar.xz" | sha256sum -c - && \
    mkdir -p /usr/local/node && \
    tar -C /usr/local/node --strip-components=1 -xf /tmp/node.tar.xz && \
    rm /tmp/node.tar.xz

ENV PATH="/usr/local/node/bin:${PATH}"

# Optional extra CA, PEM text as a build argument, for an intercepting proxy.
# Node does not read the system store, so it gets the bundle path.
ARG EXTRA_CA=""
RUN if [ -n "$EXTRA_CA" ]; then printf '%s\n' "$EXTRA_CA" > /etc/pki/ca-trust/source/anchors/extra-ca.pem; fi && \
    update-ca-trust
ENV NODE_EXTRA_CA_CERTS=/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem

# Create group and user matching the host IDs
RUN groupadd -g $GROUP_ID sandbox && \
    useradd -u $USER_ID -g $GROUP_ID -m -s /bin/bash sandbox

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
RUN printf 'min-release-age=3\nallow-scripts=@anthropic-ai/claude-code,@opencode/cli\n' > /home/sandbox/.npmrc

# Keep npm current; the version bundled with Node lags upstream releases.
RUN npm install -g npm@latest

# Override Fedora's go.env default (local): let `go install` / go.mod fetch newer
# toolchains on demand, verified against GOSUMDB.
ENV GOTOOLCHAIN=auto

# Claude Code and OpenCode. State lives in separate volumes mounted only in
# sandbox-code. OpenCode stores provider credentials under
# ~/.local/share/opencode/auth.json and global config under ~/.config/opencode.
RUN npm install -g @anthropic-ai/claude-code @opencode/cli

# Go-based LSPs, formatters, linter, debugger.
# `go install` has no min-release-age equivalent, but GOSUMDB (sum.golang.org)
# provides checksum verification by default. Versions are pinned to whatever
# was @latest at image build time — rebuild the image to update.
RUN go install golang.org/x/tools/gopls@latest && \
    go install mvdan.cc/gofumpt@latest && \
    go install golang.org/x/tools/cmd/goimports@latest && \
    go install github.com/go-delve/delve/cmd/dlv@latest && \
    go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@latest && \
    go install honnef.co/go/tools/cmd/staticcheck@latest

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

CMD ["/bin/bash"]
