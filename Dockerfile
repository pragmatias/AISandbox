# Image de base épinglable pour une reconstruction reproductible :
#   sbx-build --build-arg BASE_IMAGE=ubuntu:24.04@sha256:<digest>
ARG BASE_IMAGE=ubuntu:24.04
ARG NODE_IMAGE=node:24-bookworm-slim
ARG UV_IMAGE=ghcr.io/astral-sh/uv:latest

FROM ${NODE_IMAGE} AS node
FROM ${UV_IMAGE} AS uv

FROM ${BASE_IMAGE}

ENV DEBIAN_FRONTEND=noninteractive
ENV SHELL=/bin/bash
ENV LANG=C.UTF-8
ENV TZ=Europe/Paris

# Outils système et bibliothèques standard (pas de sudo : voir sbx-root).
# Outils propres à un projet : projects/<id>/packages (sbx-edit packages).
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
    wget \
    git \
    build-essential \
    python3 \
    python3-pip \
    python3-venv \
    ripgrep \
    fd-find \
    jq \
    unzip \
    less \
    procps \
    tzdata \
    openssh-client \
    netcat-openbsd \
    && rm -rf /var/lib/apt/lists/* \
    && ln -s /usr/bin/fdfind /usr/local/bin/fd

# Node LTS (serveurs MCP lancés via npx) et uv (outils Python)
COPY --from=node /usr/local/bin/node /usr/local/bin/node
COPY --from=node /usr/local/lib/node_modules /usr/local/lib/node_modules
RUN ln -s ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm \
    && ln -s ../lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx
COPY --from=uv /uv /uvx /usr/local/bin/

# Git en SSH à travers le proxy de la sandbox (un ProxyCommand de ~/.ssh/config reste prioritaire).
# yt-dlp (si installé via packages) utilise Node comme moteur JavaScript.
RUN printf 'Host *\n  ProxyCommand nc -X connect -x proxy:3128 %%h %%p\n' \
        > /etc/ssh/ssh_config.d/90-sbx-proxy.conf \
    && printf -- '--js-runtimes node\n' > /etc/yt-dlp.conf

# Déclarés ici : un ARG invalide le cache de tous les RUN qui le suivent
ARG HOST_USER=dev
ARG HOST_UID=1000
ARG HOST_GID=1000

# Utilisateur dev aligné sur l'UID/GID WSL2 + alias /home/<user> -> /home/dev
RUN userdel -r ubuntu 2>/dev/null || true \
    && groupadd -g "$HOST_GID" dev \
    && useradd -m -u "$HOST_UID" -g "$HOST_GID" -s /bin/bash dev \
    && if [ "$HOST_USER" != "dev" ]; then ln -sfn /home/dev "/home/$HOST_USER"; fi

# Points de montage (créés ici pour appartenir à dev) + invite repérable
RUN mkdir -p /home/dev/.claude /home/dev/.config/opencode /home/dev/.config/portctl \
        /home/dev/.local/share/opencode /home/dev/.local/state/opencode \
        /home/dev/.cache /home/dev/.npm /home/dev/.ssh \
    && chmod 700 /home/dev/.ssh \
    && printf '%s\n' "PS1='\[\e[33m\][sbx]\[\e[0m\] \w \\$ '" >> /home/dev/.bashrc \
    && chown -R dev:dev /home/dev

USER dev
CMD ["bash"]
