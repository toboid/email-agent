# Debian Trixie based, buildpack-deps lineage (ships git, curl, wget, compilers).
# Pin the suite explicitly: bare `python:3.13` will roll forward to the next Debian.
FROM python:3.13-trixie

ARG TZ
ENV TZ="$TZ"

# The python images ship no non-root user (node:24 gave us `node` for free).
ARG USERNAME=claude
ARG USER_UID=1000
ARG USER_GID=1000

# Install basic development tools and iptables/ipset
RUN apt-get update && apt-get install -y --no-install-recommends \
  less \
  git \
  procps \
  sudo \
  fzf \
  zsh \
  man-db \
  unzip \
  gnupg2 \
  gh \
  iptables \
  ipset \
  iproute2 \
  dnsutils \
  aggregate \
  jq \
  nano \
  vim \
  curl \
  wget \
  ca-certificates \
  ripgrep \
  && apt-get clean && rm -rf /var/lib/apt/lists/*

# Install Claude Code from Anthropic's signed apt repository (stable channel:
# ~1 week behind latest, skips releases with major regressions).
# The build fails closed if the signing key fingerprint doesn't match.
ARG CLAUDE_CODE_KEY_FPR=31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE
RUN install -d -m 0755 /etc/apt/keyrings && \
  curl -fsSL https://downloads.claude.ai/keys/claude-code.asc \
    -o /etc/apt/keyrings/claude-code.asc && \
  gpg --show-keys --with-colons /etc/apt/keyrings/claude-code.asc \
    | grep -q "^fpr:::::::::${CLAUDE_CODE_KEY_FPR}:" && \
  echo "deb [signed-by=/etc/apt/keyrings/claude-code.asc] https://downloads.claude.ai/claude-code/apt/stable stable main" \
    > /etc/apt/sources.list.d/claude-code.list && \
  apt-get update && apt-get install -y --no-install-recommends claude-code && \
  apt-get clean && rm -rf /var/lib/apt/lists/*

# Create the non-root user
RUN groupadd --gid "$USER_GID" "$USERNAME" \
  && useradd --uid "$USER_UID" --gid "$USER_GID" --shell /bin/zsh --create-home "$USERNAME"

# uv: fast installer/resolver, plus `uv python` and `uv tool` (pipx replacement).
# Pin a tag (e.g. :0.9.7) if you want fully reproducible builds.
COPY --from=ghcr.io/astral-sh/uv:latest /uv /uvx /usr/local/bin/

# Persist bash history.
RUN SNIPPET="export PROMPT_COMMAND='history -a' && export HISTFILE=/commandhistory/.bash_history" \
  && mkdir /commandhistory \
  && touch /commandhistory/.bash_history \
  && chown -R "$USERNAME" /commandhistory

# Set `DEVCONTAINER` environment variable to help with orientation
ENV DEVCONTAINER=true

# Create workspace and config directories and set permissions
RUN mkdir -p /workspace "/home/$USERNAME/.claude" "/home/$USERNAME/.cache/uv" \
  && chown -R "$USERNAME:$USERNAME" /workspace "/home/$USERNAME/.claude" "/home/$USERNAME/.cache"

WORKDIR /workspace

ARG GIT_DELTA_VERSION=0.18.2
RUN ARCH=$(dpkg --print-architecture) && \
  wget "https://github.com/dandavison/delta/releases/download/${GIT_DELTA_VERSION}/git-delta_${GIT_DELTA_VERSION}_${ARCH}.deb" && \
  dpkg -i "git-delta_${GIT_DELTA_VERSION}_${ARCH}.deb" && \
  rm "git-delta_${GIT_DELTA_VERSION}_${ARCH}.deb"

# Set up non-root user
USER $USERNAME

# uv-installed tools land here
ENV PATH=/home/$USERNAME/.local/bin:$PATH

# Python runtime niceties for an interactive container
ENV PYTHONUNBUFFERED=1
ENV PIP_DISABLE_PIP_VERSION_CHECK=1
# Avoids hardlink warnings when the venv and uv cache straddle a bind mount
ENV UV_LINK_MODE=copy

# Set the default shell to zsh rather than sh
ENV SHELL=/bin/zsh

# Set the default editor and visual
ENV EDITOR=nano
ENV VISUAL=nano

# Default powerline10k theme
ARG ZSH_IN_DOCKER_VERSION=1.2.0
RUN sh -c "$(wget -O- https://github.com/deluan/zsh-in-docker/releases/download/v${ZSH_IN_DOCKER_VERSION}/zsh-in-docker.sh)" -- \
  -p git \
  -p fzf \
  -a "source /usr/share/doc/fzf/examples/key-bindings.zsh" \
  -a "source /usr/share/doc/fzf/examples/completion.zsh" \
  -a "export PROMPT_COMMAND='history -a' && export HISTFILE=/commandhistory/.bash_history" \
  -x

# Python dev tooling, isolated per-tool (equivalent of the old global npm installs)
RUN uv tool install ruff && uv tool install ipython

# Copy and set up firewall script
COPY init-firewall.sh /usr/local/bin/
USER root
RUN chmod +x /usr/local/bin/init-firewall.sh && \
  echo "$USERNAME ALL=(root) NOPASSWD: /usr/local/bin/init-firewall.sh" > /etc/sudoers.d/claude-firewall && \
  chmod 0440 /etc/sudoers.d/claude-firewall

USER $USERNAME
