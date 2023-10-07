#!/usr/bin/env bash
# ============================================================
# setup.sh — All-in-One Dev + Production Chain Installer
#
# Fully Dockerized: dev toolchains + services in containers
# Target: Ubuntu 24.04 LTS · 2–5 developers
#
# Usage:
#   sudo ./setup.sh              # run all phases
#   sudo ./setup.sh 1 2 3       # run specific phases
#   sudo ./setup.sh --check      # verify installation
# ============================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF_FILE="${SCRIPT_DIR}/setup.conf"

if [[ ! -f "$CONF_FILE" ]]; then
  echo "ERROR: setup.conf not found at $CONF_FILE"; exit 1
fi
source "$CONF_FILE"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

log()  { echo -e "${CYAN}[$(date +%H:%M:%S)]${NC} $*"; }
ok()   { echo -e "${GREEN}  ✓${NC} $*"; }
warn() { echo -e "${YELLOW}  ⚠${NC} $*"; }
err()  { echo -e "${RED}  ✗${NC} $*"; }
phase_header() {
  echo ""
  echo -e "${BOLD}════════════════════════════════════════════════════════════${NC}"
  echo -e "${BOLD}  PHASE $1: $2${NC}"
  echo -e "${BOLD}════════════════════════════════════════════════════════════${NC}"
  echo ""
}

check_root() {
  [[ $EUID -eq 0 ]] || { err "Run as root (sudo)"; exit 1; }
}

check_ubuntu() {
  if ! grep -q "24.04" /etc/os-release 2>/dev/null; then
    warn "This script targets Ubuntu 24.04. Your OS may differ."
    read -rp "Continue? [y/N] " ans; [[ "$ans" =~ ^[Yy]$ ]] || exit 1
  fi
}

# ============================================================
# PHASE 1: BASE OS
# ============================================================
phase_1() {
  phase_header 1 "BASE OS"

  log "Installing base packages..."
  apt-get update -qq
  apt-get install -y -qq \
    build-essential git curl wget unzip htop tmux tree jq \
    ca-certificates gnupg lsb-release ufw fail2ban acl rsync \
    > /dev/null 2>&1
  ok "Base packages"

  log "Setting locale and timezone..."
  locale-gen "${LOCALE}" > /dev/null 2>&1
  localectl set-locale "LANG=${LOCALE}" 2>/dev/null || true
  timedatectl set-timezone "${TIMEZONE}"
  timedatectl set-ntp true
  ok "Locale: ${LOCALE}  Timezone: ${TIMEZONE}"

  log "Creating group and users..."
  groupadd -f "${DEV_GROUP}"
  for user in ${DEV_USERS}; do
    if id "${user}" &>/dev/null; then
      warn "User '${user}' exists — skipping"
    else
      useradd -m -s /bin/bash -G "${DEV_GROUP}" "${user}"
      ok "Created ${user}"
    fi
  done

  log "Creating directory structure..."
  for d in \
    "${BUILDS_DIR}" "${YOCTO_CACHE}/sstate" "${YOCTO_CACHE}/downloads" \
    "${GERRIT_DIR}/etc" "${GERRIT_DIR}/git" "${GERRIT_DIR}/index" "${GERRIT_DIR}/cache" \
    "${JENKINS_DIR}" "${ARTIFACTS_DIR}" "${POSTGRES_DIR}" \
    "${DOCKER_DATA}" "${COMPOSE_DIR}/secrets" "${IMAGES_DIR}"; do
    mkdir -p "$d"
  done
  for user in ${DEV_USERS}; do
    mkdir -p "${BUILDS_DIR}/${user}"
    chown "${user}:${DEV_GROUP}" "${BUILDS_DIR}/${user}"
  done
  chown -R root:"${DEV_GROUP}" "${YOCTO_CACHE}"
  chmod -R 2775 "${YOCTO_CACHE}"
  chmod 700 "${COMPOSE_DIR}/secrets"
  ok "Directories ready"

  if [[ "${INSTALL_UDEV_RULES}" == "yes" ]]; then
    log "Installing USB debug probe udev rules..."
    cat > /etc/udev/rules.d/99-debug-probes.rules << 'UDEV'
# ST-Link
ATTRS{idVendor}=="0483", ATTRS{idProduct}=="3748", MODE="0666", GROUP="plugdev"
ATTRS{idVendor}=="0483", ATTRS{idProduct}=="374b", MODE="0666", GROUP="plugdev"
ATTRS{idVendor}=="0483", ATTRS{idProduct}=="374e", MODE="0666", GROUP="plugdev"
# J-Link
ATTRS{idVendor}=="1366", MODE="0666", GROUP="plugdev"
# Black Magic Probe
ATTRS{idVendor}=="1d50", ATTRS{idProduct}=="6018", MODE="0666", GROUP="plugdev"
# FTDI
ATTRS{idVendor}=="0403", MODE="0666", GROUP="plugdev"
# CP210x
ATTRS{idVendor}=="10c4", MODE="0666", GROUP="plugdev"
UDEV
    udevadm control --reload-rules; udevadm trigger
    for user in ${DEV_USERS}; do usermod -aG plugdev "${user}" 2>/dev/null || true; done
    ok "Udev rules installed"
  fi

  log "Configuring firewall..."
  ufw --force reset > /dev/null 2>&1
  ufw default deny incoming > /dev/null 2>&1
  ufw default allow outgoing > /dev/null 2>&1
  for port in ssh "${GERRIT_HTTP_PORT}/tcp" "${GERRIT_SSH_PORT}/tcp" \
    "${JENKINS_HTTP_PORT}/tcp" "${MINIO_API_PORT}/tcp" "${MINIO_CONSOLE_PORT}/tcp"; do
    ufw allow "$port" > /dev/null 2>&1
  done
  ufw --force enable > /dev/null 2>&1
  ok "Firewall active"

  ok "Phase 1 complete"
}

# ============================================================
# PHASE 2: DOCKER
# ============================================================
phase_2() {
  phase_header 2 "DOCKER ENGINE + COMPOSE"

  if command -v docker &>/dev/null; then
    warn "Docker already installed: $(docker --version)"
  else
    log "Installing Docker Engine..."
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg | \
      gpg --dearmor -o /etc/apt/keyrings/docker.gpg 2>/dev/null
    chmod a+r /etc/apt/keyrings/docker.gpg
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
      https://download.docker.com/linux/ubuntu $(lsb_release -cs) stable" \
      > /etc/apt/sources.list.d/docker.list
    apt-get update -qq
    apt-get install -y -qq docker-ce docker-ce-cli containerd.io \
      docker-buildx-plugin docker-compose-plugin > /dev/null 2>&1
    ok "Docker installed"
  fi

  log "Configuring Docker data root..."
  mkdir -p "${DOCKER_DATA}"
  cat > /etc/docker/daemon.json << DJSON
{
  "data-root": "${DOCKER_DATA}",
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "3" }
}
DJSON
  systemctl restart docker
  ok "Data root: ${DOCKER_DATA}"

  for user in ${DEV_USERS}; do
    usermod -aG docker "${user}" 2>/dev/null || true
  done
  ok "Developers added to docker group"

  docker run --rm hello-world > /dev/null 2>&1 && ok "Docker verified"

  ok "Phase 2 complete"
}

# ============================================================
# PHASE 3: DEV CONTAINER IMAGES
# ============================================================
phase_3() {
  phase_header 3 "DEV CONTAINER IMAGES"

  # fw-build
  log "Building fw-build..."
  cat > "${IMAGES_DIR}/Dockerfile.fw" << 'EOF'
FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y \
  gcc-arm-none-eabi binutils-arm-none-eabi \
  gdb-multiarch openocd stlink-tools \
  cmake ninja-build make \
  python3 python3-pip python3-venv \
  git curl wget unzip gnupg zip locales \
  && locale-gen en_US.UTF-8 && rm -rf /var/lib/apt/lists/*
ENV LANG=en_US.UTF-8
WORKDIR /workspace
ARG UID=1000
ARG GID=1000
RUN groupadd -g ${GID} dev && useradd -m -u ${UID} -g ${GID} -s /bin/bash dev
USER dev
EOF
  docker build -t fw-build:latest -t fw-build:1.0 \
    -f "${IMAGES_DIR}/Dockerfile.fw" "${IMAGES_DIR}" > /dev/null 2>&1
  ok "fw-build:1.0"

  # desktop-build
  log "Building desktop-build..."
  cat > "${IMAGES_DIR}/Dockerfile.desktop" << 'EOF'
FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y \
  gcc g++ clang clang-format clang-tidy \
  cmake ninja-build make pkg-config \
  python3 python3-pip python3-venv \
  libssl-dev libcurl4-openssl-dev \
  git curl wget unzip gnupg zip locales \
  && locale-gen en_US.UTF-8 && rm -rf /var/lib/apt/lists/*
ENV LANG=en_US.UTF-8
WORKDIR /workspace
ARG UID=1000
ARG GID=1000
RUN groupadd -g ${GID} dev && useradd -m -u ${UID} -g ${GID} -s /bin/bash dev
USER dev
EOF
  docker build -t desktop-build:latest -t desktop-build:1.0 \
    -f "${IMAGES_DIR}/Dockerfile.desktop" "${IMAGES_DIR}" > /dev/null 2>&1
  ok "desktop-build:1.0"

  # yocto-build
  log "Building yocto-build..."
  cat > "${IMAGES_DIR}/Dockerfile.yocto" << 'EOF'
FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y \
  gawk wget git diffstat unzip texinfo gcc \
  build-essential chrpath socat cpio \
  python3 python3-pip python3-pexpect python3-subunit \
  python3-git python3-jinja2 \
  xz-utils debianutils iputils-ping \
  zstd liblz4-tool file locales libacl1 \
  tmux lz4 gnupg zip curl ca-certificates \
  && locale-gen en_US.UTF-8 && rm -rf /var/lib/apt/lists/*
ENV LANG=en_US.UTF-8
ARG UID=1000
ARG GID=1000
RUN groupadd -g ${GID} dev && useradd -m -u ${UID} -g ${GID} -s /bin/bash dev
RUN mkdir -p /srv/builds /srv/yocto-cache/sstate /srv/yocto-cache/downloads && \
    chown -R dev:dev /srv/builds /srv/yocto-cache
USER dev
WORKDIR /workspace
RUN echo 'export SSTATE_DIR="/srv/yocto-cache/sstate"' >> /home/dev/.yocto-env && \
    echo 'export DL_DIR="/srv/yocto-cache/downloads"' >> /home/dev/.yocto-env
EOF
  docker build -t yocto-build:latest -t yocto-build:1.0 \
    -f "${IMAGES_DIR}/Dockerfile.yocto" "${IMAGES_DIR}" > /dev/null 2>&1
  ok "yocto-build:1.0"

  # ci-signer
  log "Building ci-signer..."
  cat > "${IMAGES_DIR}/Dockerfile.signer" << 'EOF'
FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y \
  gnupg zip unzip tar xz-utils curl wget jq \
  python3 python3-pip \
  && pip3 install --break-system-packages cyclonedx-bom \
  && rm -rf /var/lib/apt/lists/*
WORKDIR /workspace
EOF
  docker build -t ci-signer:latest -t ci-signer:1.0 \
    -f "${IMAGES_DIR}/Dockerfile.signer" "${IMAGES_DIR}" > /dev/null 2>&1
  ok "ci-signer:1.0"

  ok "Phase 3 complete"
}

# ============================================================
# PHASE 4: DEVCONTAINER TEMPLATES
# ============================================================
phase_4() {
  phase_header 4 "DEVCONTAINER TEMPLATES"

  local T="${COMPOSE_DIR}/devcontainer-templates"
  mkdir -p "${T}/firmware/.devcontainer" "${T}/desktop/.devcontainer" "${T}/yocto/.devcontainer"

  cat > "${T}/firmware/.devcontainer/devcontainer.json" << 'EOF'
{
  "name": "Firmware Dev",
  "image": "fw-build:1.0",
  "runArgs": ["--network=host", "--device-cgroup-rule=a *:* rwm"],
  "mounts": [
    "source=${localWorkspaceFolder},target=/workspace,type=bind,consistency=cached",
    "source=/dev/bus/usb,target=/dev/bus/usb,type=bind"
  ],
  "workspaceFolder": "/workspace",
  "containerUser": "dev",
  "remoteUser": "dev",
  "customizations": {
    "vscode": {
      "extensions": ["ms-vscode.cpptools","ms-vscode.cmake-tools","marus25.cortex-debug"]
    }
  },
  "postCreateCommand": "echo '✓ Firmware dev ready — '$(arm-none-eabi-gcc --version | head -1)"
}
EOF
  ok "Firmware template"

  cat > "${T}/desktop/.devcontainer/devcontainer.json" << 'EOF'
{
  "name": "Desktop Dev",
  "image": "desktop-build:1.0",
  "runArgs": ["--network=host"],
  "mounts": ["source=${localWorkspaceFolder},target=/workspace,type=bind,consistency=cached"],
  "workspaceFolder": "/workspace",
  "containerUser": "dev",
  "remoteUser": "dev",
  "customizations": {
    "vscode": {
      "extensions": ["ms-vscode.cpptools","ms-vscode.cmake-tools","llvm-vs-code-extensions.vscode-clangd"]
    }
  },
  "postCreateCommand": "echo '✓ Desktop dev ready — '$(gcc --version | head -1)"
}
EOF
  ok "Desktop template"

  cat > "${T}/yocto/.devcontainer/devcontainer.json" << EOF
{
  "name": "Yocto Dev",
  "image": "yocto-build:1.0",
  "runArgs": ["--network=host"],
  "mounts": [
    "source=\${localWorkspaceFolder},target=/workspace,type=bind,consistency=cached",
    "source=${YOCTO_CACHE}/sstate,target=/srv/yocto-cache/sstate,type=bind",
    "source=${YOCTO_CACHE}/downloads,target=/srv/yocto-cache/downloads,type=bind",
    "source=${BUILDS_DIR},target=/srv/builds,type=bind"
  ],
  "workspaceFolder": "/workspace",
  "containerUser": "dev",
  "remoteUser": "dev",
  "postCreateCommand": "echo '✓ Yocto dev ready — shared sstate at /srv/yocto-cache/sstate'"
}
EOF
  ok "Yocto template"

  ok "Phase 4 complete"
}

# ============================================================
# PHASE 5: SERVICES
# ============================================================
phase_5() {
  phase_header 5 "SERVICES"

  # Secrets
  if [[ ! -f "${COMPOSE_DIR}/secrets/pg_pass.txt" ]]; then
    log "Generating secrets..."
    openssl rand -base64 24 > "${COMPOSE_DIR}/secrets/pg_pass.txt"
    openssl rand -base64 24 > "${COMPOSE_DIR}/secrets/minio_pass.txt"
    chmod 600 "${COMPOSE_DIR}/secrets/"*.txt
    ok "Secrets generated"
    echo "  PostgreSQL: $(cat "${COMPOSE_DIR}/secrets/pg_pass.txt")"
    echo "  MinIO:      $(cat "${COMPOSE_DIR}/secrets/minio_pass.txt")"
  else
    warn "Secrets exist — not overwriting"
  fi

  local PG_PASS MINIO_PASS DOCKER_GID
  PG_PASS="$(cat "${COMPOSE_DIR}/secrets/pg_pass.txt")"
  MINIO_PASS="$(cat "${COMPOSE_DIR}/secrets/minio_pass.txt")"
  DOCKER_GID="$(getent group docker | cut -d: -f3)"

  # Gerrit config
  log "Writing Gerrit config..."
  cat > "${GERRIT_DIR}/etc/gerrit.config" << GCONF
[gerrit]
  basePath = git
  canonicalWebUrl = http://${MACHINE_IP}:${GERRIT_HTTP_PORT}/
[database]
  type = postgresql
  hostname = postgres
  database = ${POSTGRES_DB}
  username = ${POSTGRES_USER}
[auth]
  type = DEVELOPMENT_BECOME_ANY_ACCOUNT
[sshd]
  listenAddress = *:29418
[httpd]
  listenUrl = http://*:8080/
[receive]
  enableSignedPush = false
[plugins]
  allowRemoteAdmin = true
GCONF
  cat > "${GERRIT_DIR}/etc/secure.config" << GSEC
[database]
  password = ${PG_PASS}
GSEC
  chmod 600 "${GERRIT_DIR}/etc/secure.config"
  chown -R 1000:1000 "${GERRIT_DIR}"
  ok "Gerrit config"

  chown -R 1000:"${DOCKER_GID}" "${JENKINS_DIR}" 2>/dev/null || true

  # Compose
  log "Writing docker-compose.yml..."
  cat > "${COMPOSE_DIR}/docker-compose.yml" << COMPOSEYML
name: production-chain
services:
  postgres:
    image: ${POSTGRES_IMAGE}
    restart: unless-stopped
    environment:
      POSTGRES_DB: ${POSTGRES_DB}
      POSTGRES_USER: ${POSTGRES_USER}
      POSTGRES_PASSWORD: "${PG_PASS}"
    volumes:
      - ${POSTGRES_DIR}:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U ${POSTGRES_USER}"]
      interval: 10s
      timeout: 5s
      retries: 5

  gerrit:
    image: ${GERRIT_IMAGE}
    restart: unless-stopped
    depends_on:
      postgres:
        condition: service_healthy
    ports:
      - "${GERRIT_HTTP_PORT}:8080"
      - "${GERRIT_SSH_PORT}:29418"
    volumes:
      - ${GERRIT_DIR}/etc:/var/gerrit/etc
      - ${GERRIT_DIR}/git:/var/gerrit/git
      - ${GERRIT_DIR}/index:/var/gerrit/index
      - ${GERRIT_DIR}/cache:/var/gerrit/cache

  jenkins:
    image: ${JENKINS_IMAGE}
    restart: unless-stopped
    ports:
      - "${JENKINS_HTTP_PORT}:8080"
      - "50000:50000"
    volumes:
      - ${JENKINS_DIR}:/var/jenkins_home
      - /var/run/docker.sock:/var/run/docker.sock
      - ${BUILDS_DIR}:/srv/builds
      - ${ARTIFACTS_DIR}:/srv/artifacts
    environment:
      JAVA_OPTS: "-Xmx2g -Xms512m"
    group_add:
      - "${DOCKER_GID}"

  minio:
    image: ${MINIO_IMAGE}
    restart: unless-stopped
    command: server /data --console-address ":9001"
    ports:
      - "${MINIO_API_PORT}:9000"
      - "${MINIO_CONSOLE_PORT}:9001"
    volumes:
      - ${ARTIFACTS_DIR}:/data
    environment:
      MINIO_ROOT_USER: ${MINIO_ROOT_USER}
      MINIO_ROOT_PASSWORD: "${MINIO_PASS}"
COMPOSEYML
  ok "docker-compose.yml"

  # Systemd
  log "Creating systemd service..."
  cat > /etc/systemd/system/production-chain.service << SYSUNIT
[Unit]
Description=Production Chain Services
Requires=docker.service
After=docker.service
[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=${COMPOSE_DIR}
ExecStart=/usr/bin/docker compose up -d
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=180
[Install]
WantedBy=multi-user.target
SYSUNIT
  systemctl daemon-reload
  systemctl enable production-chain > /dev/null 2>&1
  ok "Systemd service enabled"

  # Start
  log "Starting services..."
  cd "${COMPOSE_DIR}"
  docker compose pull --quiet 2>/dev/null || true
  docker compose up -d 2>&1 | tail -5
  log "Waiting 20s for services..."
  sleep 20

  # MinIO buckets
  log "Configuring MinIO buckets..."
  if ! command -v mc &>/dev/null; then
    curl -sSL https://dl.min.io/client/mc/release/linux-amd64/mc -o /usr/local/bin/mc
    chmod +x /usr/local/bin/mc
  fi
  local retries=0
  while ! mc alias set local "http://localhost:${MINIO_API_PORT}" \
    "${MINIO_ROOT_USER}" "${MINIO_PASS}" --api s3v4 > /dev/null 2>&1; do
    retries=$((retries + 1))
    [[ $retries -ge 10 ]] && { warn "MinIO not reachable — configure buckets manually"; break; }
    sleep 5
  done
  if mc alias list local > /dev/null 2>&1; then
    mc mb --ignore-existing local/releases > /dev/null 2>&1
    mc mb --ignore-existing local/ci-artifacts > /dev/null 2>&1
    mc mb --ignore-existing local/keys > /dev/null 2>&1
    mc ilm rule add local/ci-artifacts --expire-days 90 > /dev/null 2>&1 || true
    ok "MinIO buckets: releases, ci-artifacts, keys"
  fi

  ok "Phase 5 complete"
}

# ============================================================
# PHASE 6: SECURITY
# ============================================================
phase_6() {
  phase_header 6 "SECURITY"

  log "Hardening SSH..."
  local SSHD="/etc/ssh/sshd_config"
  cp "${SSHD}" "${SSHD}.bak.$(date +%s)" 2>/dev/null || true
  for setting in "PermitRootLogin no" "MaxAuthTries 3" "X11Forwarding no" \
    "AllowGroups ${DEV_GROUP} sudo"; do
    key="${setting%% *}"
    if grep -q "^${key}" "${SSHD}"; then
      sed -i "s|^${key}.*|${setting}|" "${SSHD}"
    else
      echo "${setting}" >> "${SSHD}"
    fi
  done
  systemctl reload sshd 2>/dev/null || systemctl reload ssh 2>/dev/null || true
  ok "SSH hardened (password auth still on — disable after setting up keys)"

  systemctl enable fail2ban > /dev/null 2>&1
  systemctl start fail2ban 2>/dev/null || true
  ok "fail2ban enabled"

  # GPG
  if [[ -f "${COMPOSE_DIR}/secrets/release-key.sec.asc" ]]; then
    warn "GPG release key exists — skipping"
  else
    echo ""
    read -rp "  Generate GPG release key now? [y/N] " gen_gpg
    if [[ "$gen_gpg" =~ ^[Yy]$ ]]; then
      read -rp "  Key name (e.g. 'MyProject Release Key'): " key_name
      read -rp "  Key email (e.g. release@company.com): " key_email
      gpg --batch --gen-key << GPGEOF
Key-Type: eddsa
Key-Curve: ed25519
Name-Real: ${key_name}
Name-Email: ${key_email}
Expire-Date: 2y
%no-protection
%commit
GPGEOF
      gpg --export-secret-keys --armor "${key_email}" > "${COMPOSE_DIR}/secrets/release-key.sec.asc"
      gpg --export --armor "${key_email}" > "${COMPOSE_DIR}/secrets/release-key.pub.asc"
      chmod 600 "${COMPOSE_DIR}/secrets/release-key.sec.asc"
      mc cp "${COMPOSE_DIR}/secrets/release-key.pub.asc" local/keys/ > /dev/null 2>&1 || true
      ok "GPG key generated"
      warn "Add passphrase protection for production use"
    else
      warn "Skipped — generate later"
    fi
  fi

  # Backup cron
  log "Creating backup cron..."
  cat > /etc/cron.daily/backup-production-chain << BACKUP
#!/bin/bash
DEST="/mnt/backup/production-chain"  # CHANGE THIS
mkdir -p "\${DEST}"
rsync -a --delete ${GERRIT_DIR}/git/ "\${DEST}/gerrit-git/"
rsync -a --delete ${ARTIFACTS_DIR}/ "\${DEST}/artifacts/"
rsync -a --delete --include='jobs/***' --include='*.xml' --exclude='*' \
  ${JENKINS_DIR}/ "\${DEST}/jenkins/"
docker compose -f ${COMPOSE_DIR}/docker-compose.yml exec -T postgres \
  pg_dump -U ${POSTGRES_USER} ${POSTGRES_DB} > "\${DEST}/gerrit-db-\$(date +%Y%m%d).sql" 2>/dev/null
cp -a ${COMPOSE_DIR}/secrets/ "\${DEST}/secrets/"
find "\${DEST}" -name "gerrit-db-*.sql" -mtime +7 -delete
echo "[\$(date)] Backup done" >> /var/log/production-chain-backup.log
BACKUP
  chmod +x /etc/cron.daily/backup-production-chain
  ok "Backup cron template (edit DEST before use)"

  ok "Phase 6 complete"
}

# ============================================================
# PHASE 7: WRAPPER SCRIPTS
# ============================================================
phase_7() {
  phase_header 7 "WRAPPER SCRIPTS + ONBOARDING"

  local B="/usr/local/bin"

  cat > "${B}/dev-fw" << 'WRAP'
#!/usr/bin/env bash
set -euo pipefail
WS="${1:-$(pwd)}"; echo "🔧 Firmware — $(basename "$WS")"
exec docker run --rm -it --name "fw-$(whoami)-$$" \
  --user "$(id -u):$(id -g)" --network host \
  --device-cgroup-rule='a *:* rwm' -v /dev/bus/usb:/dev/bus/usb \
  -v "${WS}:/workspace" -v "${HOME}/.gitconfig:/home/dev/.gitconfig:ro" \
  -w /workspace fw-build:1.0 bash
WRAP
  chmod +x "${B}/dev-fw"; ok "dev-fw"

  cat > "${B}/dev-desktop" << 'WRAP'
#!/usr/bin/env bash
set -euo pipefail
WS="${1:-$(pwd)}"; echo "🖥️  Desktop — $(basename "$WS")"
exec docker run --rm -it --name "desk-$(whoami)-$$" \
  --user "$(id -u):$(id -g)" --network host \
  -v "${WS}:/workspace" -v "${HOME}/.gitconfig:/home/dev/.gitconfig:ro" \
  -w /workspace desktop-build:1.0 bash
WRAP
  chmod +x "${B}/dev-desktop"; ok "dev-desktop"

  cat > "${B}/dev-yocto" << WRAP
#!/usr/bin/env bash
set -euo pipefail
WS="\${1:-\$(pwd)}"; BD="${BUILDS_DIR}/\$(whoami)/yocto-tmp"; mkdir -p "\${BD}"
echo "🍳 Yocto — \$(basename "\$WS") → \${BD}"
exec docker run --rm -it --name "yocto-\$(whoami)-\$\$" \\
  --user "\$(id -u):\$(id -g)" --network host \\
  -v "\${WS}:/workspace" -v "\${BD}:/srv/builds" \\
  -v "${YOCTO_CACHE}/sstate:/srv/yocto-cache/sstate" \\
  -v "${YOCTO_CACHE}/downloads:/srv/yocto-cache/downloads" \\
  -v "\${HOME}/.gitconfig:/home/dev/.gitconfig:ro" \\
  -w /workspace yocto-build:1.0 bash
WRAP
  chmod +x "${B}/dev-yocto"; ok "dev-yocto"

  cat > "${B}/setup-gerrit-hook" << WRAP
#!/usr/bin/env bash
set -euo pipefail
[[ -d .git ]] || { echo "Not a Git repo"; exit 1; }
HOST="\${1:-localhost}"; PORT="\${2:-${GERRIT_SSH_PORT}}"
mkdir -p .git/hooks
scp -p -P "\${PORT}" "\$(whoami)@\${HOST}:hooks/commit-msg" .git/hooks/
chmod +x .git/hooks/commit-msg
echo "✓ Gerrit commit-msg hook installed"
WRAP
  chmod +x "${B}/setup-gerrit-hook"; ok "setup-gerrit-hook"

  # Onboarding doc
  cat > "${COMPOSE_DIR}/ONBOARDING.md" << ONBOARD
# Developer Onboarding

## First-time setup
\`\`\`bash
ssh your-username@${MACHINE_IP}
git config --global user.name "Your Name"
git config --global user.email "you@company.com"
# Add SSH key to Gerrit: http://${MACHINE_IP}:${GERRIT_HTTP_PORT} → Settings → SSH Keys
git clone ssh://\$(whoami)@${MACHINE_IP}:${GERRIT_SSH_PORT}/my-project
cd my-project && setup-gerrit-hook ${MACHINE_IP}
\`\`\`

## Wrapper commands
| Command | What it does |
|---------|-------------|
| \`dev-fw\` | Firmware build shell (mounts current dir) |
| \`dev-desktop\` | Desktop build shell |
| \`dev-yocto\` | Yocto build shell (shared sstate-cache) |
| \`setup-gerrit-hook\` | Install Gerrit hook in current repo |

## Service URLs
| Service | URL |
|---------|-----|
| Gerrit | http://${MACHINE_IP}:${GERRIT_HTTP_PORT} |
| Jenkins | http://${MACHINE_IP}:${JENKINS_HTTP_PORT} |
| MinIO | http://${MACHINE_IP}:${MINIO_CONSOLE_PORT} |
ONBOARD
  ok "ONBOARDING.md"

  ok "Phase 7 complete"
}

# ============================================================
# VERIFICATION
# ============================================================
run_check() {
  echo -e "\n${BOLD}  INSTALLATION CHECK${NC}\n"
  local pass=0 fail=0
  ci() {
    if eval "$2" > /dev/null 2>&1; then ok "$1"; pass=$((pass+1))
    else err "$1"; fail=$((fail+1)); fi
  }
  ci "Docker" "command -v docker"
  ci "Docker Compose" "docker compose version"
  ci "Docker data root" "docker info 2>/dev/null | grep -q '${DOCKER_DATA}'"
  ci "fw-build:1.0" "docker image inspect fw-build:1.0"
  ci "desktop-build:1.0" "docker image inspect desktop-build:1.0"
  ci "yocto-build:1.0" "docker image inspect yocto-build:1.0"
  ci "ci-signer:1.0" "docker image inspect ci-signer:1.0"
  ci "Devcontainer templates" "test -d ${COMPOSE_DIR}/devcontainer-templates"
  ci "docker-compose.yml" "test -f ${COMPOSE_DIR}/docker-compose.yml"
  ci "Gerrit running" "curl -sf http://localhost:${GERRIT_HTTP_PORT}/ -o /dev/null"
  ci "Jenkins running" "curl -sf http://localhost:${JENKINS_HTTP_PORT}/ -o /dev/null"
  ci "MinIO running" "curl -sf http://localhost:${MINIO_API_PORT}/minio/health/live"
  ci "fail2ban" "systemctl is-active fail2ban"
  ci "Backup cron" "test -x /etc/cron.daily/backup-production-chain"
  ci "dev-fw" "test -x /usr/local/bin/dev-fw"
  ci "dev-desktop" "test -x /usr/local/bin/dev-desktop"
  ci "dev-yocto" "test -x /usr/local/bin/dev-yocto"
  ci "Firewall" "ufw status | grep -q active"
  echo -e "\n  ${GREEN}Passed: ${pass}${NC}  ${RED}Failed: ${fail}${NC}\n"
  [[ $fail -eq 0 ]] && ok "All checks passed" || { warn "Re-run failed phases"; return 1; }
}

# ============================================================
# MAIN
# ============================================================
main() {
  case "${1:-}" in
    --help|-h) cat << 'H'
Usage: sudo ./setup.sh [PHASES...]   or   sudo ./setup.sh --check
Phases: 1=OS  2=Docker  3=Images  4=Devcontainers  5=Services  6=Security  7=Wrappers
H
    exit 0 ;;
    --check) run_check; exit $? ;;
  esac

  check_root; check_ubuntu

  echo -e "\n${BOLD}╔══════════════════════════════════════════════════════════╗${NC}"
  echo -e "${BOLD}║  Production Chain — All-in-Docker Setup                 ║${NC}"
  echo -e "${BOLD}╚══════════════════════════════════════════════════════════╝${NC}\n"
  log "Config: ${CONF_FILE}"
  log "IP: ${MACHINE_IP}  Users: ${DEV_USERS}\n"

  local phases=()
  if [[ $# -eq 0 ]]; then phases=(1 2 3 4 5 6 7); else phases=("$@"); fi

  local t=$SECONDS
  for p in "${phases[@]}"; do
    case "$p" in
      1) phase_1;; 2) phase_2;; 3) phase_3;; 4) phase_4;;
      5) phase_5;; 6) phase_6;; 7) phase_7;; *) warn "Unknown phase: $p";;
    esac
  done

  echo -e "\n${GREEN}${BOLD}  DONE ($(( SECONDS - t ))s)${NC}\n"
  echo "  Next:"
  echo "    sudo passwd dev-alice"
  echo "    Gerrit:  http://${MACHINE_IP}:${GERRIT_HTTP_PORT}"
  echo "    Jenkins: http://${MACHINE_IP}:${JENKINS_HTTP_PORT}"
  echo "    MinIO:   http://${MACHINE_IP}:${MINIO_CONSOLE_PORT}"
  echo "    Verify:  sudo ./setup.sh --check"
  echo ""
}

main "$@"
