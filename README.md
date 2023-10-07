# Production Chain — All-in-Docker

A fully containerized development and CI/CD infrastructure for teams building firmware (ARM Cortex-M), embedded Linux (Yocto/Buildroot), and desktop applications. Everything runs in Docker on a single Ubuntu 24.04 LTS machine serving 2–5 developers.

No native toolchains on the host. No "works on my machine." One script, one config file, thirty minutes.

---

## Table of Contents

- [Overview](#overview)
- [Architecture](#architecture)
- [Hardware Requirements](#hardware-requirements)
- [Repository Contents](#repository-contents)
- [Quick Start](#quick-start)
- [Configuration Reference](#configuration-reference)
- [Installation Phases](#installation-phases)
- [Dev Container Images](#dev-container-images)
- [Services](#services)
- [Wrapper Scripts](#wrapper-scripts)
- [Developer Onboarding](#developer-onboarding)
- [Daily Workflow](#daily-workflow)
- [VS Code Devcontainers](#vs-code-devcontainers)
- [Disk Layout](#disk-layout)
- [Network & Ports](#network--ports)
- [Backups](#backups)
- [Maintenance](#maintenance)
- [Scaling & Exit Plan](#scaling--exit-plan)
- [Troubleshooting](#troubleshooting)
- [Documentation](#documentation)
- [License](#license)

---

## Overview

This repository provides everything needed to stand up a complete software production chain on a single machine:

- **Dev environments** — containerized build toolchains for firmware, desktop, and embedded Linux. Developers SSH in and use wrapper scripts (`dev-fw`, `dev-desktop`, `dev-yocto`) or VS Code devcontainers to enter isolated, reproducible build shells.
- **Code review** — Gerrit with mandatory review, CI gating, and Jira key enforcement.
- **CI/CD** — Jenkins building inside Docker with pinned toolchain images. Release archives are signed with GPG and published to MinIO.
- **Artifact storage** — MinIO (S3-compatible) with separate buckets for releases, CI artifacts (90-day auto-expire), and public keys.
- **Process documentation** — comprehensive HTML reference covering rules, specs traceability, workflow, packaging, security, and operations.

The design philosophy: start simple on one machine, split later when you outgrow it.

---

## Architecture

```
┌─────────────────────────────────────────────────────────┐
│  UBUNTU 24.04 LTS (host)                                │
│                                                         │
│  Host-only: SSH, udev (USB probes), Docker Engine       │
│                                                         │
│  ┌────────────────────────────────────────────────────┐  │
│  │  DOCKER                                            │  │
│  │                                                    │  │
│  │  Dev containers:          Service containers:      │  │
│  │  ┌──────────────┐        ┌───────────────────┐    │  │
│  │  │ fw-build     │        │ Gerrit    :8080    │    │  │
│  │  │ desktop-build│        │ Jenkins   :8090    │    │  │
│  │  │ yocto-build  │        │ MinIO     :9000    │    │  │
│  │  │ ci-signer    │        │ PostgreSQL         │    │  │
│  │  └──────────────┘        └───────────────────┘    │  │
│  │                                                    │  │
│  │  Bind mounts:                                      │  │
│  │    /srv/builds, /srv/yocto-cache, /srv/artifacts   │  │
│  └────────────────────────────────────────────────────┘  │
└─────────────────────────────────────────────────────────┘
```

**Why all-in-Docker?**

- Reproducible toolchains — every developer and CI job uses the exact same image
- No host pollution — no conflicting package versions, no stale system libraries
- Easy versioning — bump image tag, update wrappers, done
- Portable — `docker compose down` → rsync → `docker compose up -d` on a new machine

**What stays on the host (and why):**

- **SSH** — developers need to log in
- **Docker Engine** — runs everything else
- **udev rules** — USB debug probes (J-Link, ST-Link) must be recognized by the kernel before Docker can pass them through
- **Git** — for basic operations outside containers

---

## Hardware Requirements

| Component | Minimum | Recommended | Notes |
|-----------|---------|-------------|-------|
| **CPU** | 8 cores / 16 threads | 16 cores / 32 threads | Yocto builds + Jenkins + concurrent devs |
| **RAM** | 32 GB | 64 GB | Yocto alone can consume 24 GB. OOM kills corrupt sstate-cache. |
| **Primary disk** | 1 TB NVMe | 2 TB NVMe | SSD is non-negotiable for build I/O |
| **Network** | 1 Gbps wired | 1 Gbps wired | Yocto source fetching, Gerrit clones |
| **USB** | USB 2.0 | USB 3.0 | JTAG/SWD probes, serial consoles |

> **Don't underspec RAM.** With Docker overhead, a Yocto build + Jenkins job + IDE session can exceed 32 GB. OOM kills during Yocto builds corrupt the shared sstate-cache and waste hours for the whole team.

---

## Repository Contents

```
production-chain-kit/
├── index.html                 Landing page — card links to all docs
├── production-chain.html      Process documentation (7 tabs)
├── setup-guide.html           Installation walkthrough (7 tabs)
├── setup.sh                   Automated installer (768 lines, 7 phases)
├── setup.conf                 Configuration — edit before running
├── README.md                  This file
└── .gitignore                 Excludes secrets, editor files
```

| File | Size | What it covers |
|------|------|----------------|
| `index.html` | 13 KB | Hub page linking to all documentation. Same theme system as other docs. |
| `production-chain.html` | 59 KB | Rules & policy, specs & requirements traceability, Git workflow, CI pipeline, packaging format, security (GPG, checksums, SBOM), operations (retention, rollback, OTA, delivery). |
| `setup-guide.html` | 45 KB | Prerequisites, configuration reference, how to run each phase, verification checklist, developer onboarding walkthrough, maintenance procedures, troubleshooting tables. |
| `setup.sh` | 26 KB | The installer. 7 phases, idempotent (safe to re-run), phases runnable individually or all at once. |
| `setup.conf` | 2 KB | All tuneable parameters: IP, timezone, usernames, ports, disk paths, Yocto thread limits. |

All HTML docs share a design system (dark theme, tabbed layout) and support **6 color themes**: Midnight, Daylight, Solarized, Terminal, Nord, Paper. Theme choice persists across pages via localStorage.

---

## Quick Start

```bash
# 1. Copy files to your Ubuntu 24.04 machine
scp -r production-chain-kit/ user@machine:~/

# 2. SSH in
ssh user@machine
cd production-chain-kit

# 3. Edit configuration (MACHINE_IP and DEV_USERS at minimum)
nano setup.conf

# 4. Run the installer
chmod +x setup.sh
sudo ./setup.sh                 # All 7 phases (~30 min)

# 5. Verify
sudo ./setup.sh --check         # 17+ automated checks

# 6. Set developer passwords
sudo passwd dev-alice
sudo passwd dev-bob

# 7. Access services
#    Gerrit:  http://MACHINE_IP:8080
#    Jenkins: http://MACHINE_IP:8090
#    MinIO:   http://MACHINE_IP:9001
```

---

## Configuration Reference

Edit `setup.conf` before running. Every setting has a default — change only what differs for your environment.

| Setting | Default | Change if… |
|---------|---------|------------|
| `MACHINE_IP` | `192.168.1.100` | **Always change.** Your machine's LAN IP. Used in Gerrit URLs, firewall rules. |
| `TIMEZONE` | `Europe/Paris` | Different timezone. Affects all service timestamps. |
| `LOCALE` | `en_US.UTF-8` | Different locale needed. |
| `DEV_USERS` | `"dev-alice dev-bob"` | **Always change.** Space-separated list of developer usernames to create. |
| `DEV_GROUP` | `developers` | You want a different group name. |
| `SRV_ROOT` | `/srv` | Service data should live on a different mount point. |
| `DOCKER_DATA` | `/srv/docker-data` | Docker images/layers should go elsewhere. |
| `GERRIT_HTTP_PORT` | `8080` | Port conflict on your machine. |
| `GERRIT_SSH_PORT` | `29418` | Port conflict. |
| `JENKINS_HTTP_PORT` | `8090` | Port conflict. |
| `MINIO_API_PORT` | `9000` | Port conflict. |
| `MINIO_CONSOLE_PORT` | `9001` | Port conflict. |
| `MINIO_ROOT_USER` | `admin` | Different admin username preferred. |
| `YOCTO_BB_THREADS` | `8` | More/fewer cores. Rule of thumb: half your total cores. |
| `YOCTO_PARALLEL_MAKE` | `8` | Same as above. |
| `INSTALL_UDEV_RULES` | `yes` | Set to `no` if you don't use USB debug probes. |

> **MACHINE_IP is critical.** Gerrit uses it for its canonical URL. If wrong, Gerrit links in emails and Jenkins webhooks will break. Use `ip addr show` to find your LAN IP.

---

## Installation Phases

Run all phases: `sudo ./setup.sh`
Run specific phases: `sudo ./setup.sh 1 2 3`
Verify: `sudo ./setup.sh --check`

| # | Phase | Duration | What it does |
|---|-------|----------|-------------|
| 1 | **Base OS** | 1–2 min | Installs packages (git, curl, htop, tmux, etc.), sets locale and timezone, creates developer accounts and group, creates `/srv` directory structure, installs udev rules for USB debug probes (ST-Link, J-Link, Black Magic Probe, FTDI), configures UFW firewall. |
| 2 | **Docker** | 2–3 min | Installs Docker Engine + Compose plugin from official repo, moves data root to `/srv/docker-data`, configures log rotation (10 MB × 3 files), adds developers to `docker` group. |
| 3 | **Dev Images** | 5–10 min | Builds 4 Docker images from Dockerfiles stored in `/opt/production-chain/images/`. See [Dev Container Images](#dev-container-images) below. |
| 4 | **Devcontainers** | < 1 min | Generates `.devcontainer/devcontainer.json` templates for firmware, desktop, and Yocto projects. Ready to copy into any project for VS Code "Reopen in Container." |
| 5 | **Services** | 3–5 min | Generates random secrets (PostgreSQL + MinIO passwords), writes Gerrit config, creates `docker-compose.yml`, creates systemd unit for auto-start, pulls and starts all containers, installs MinIO client (`mc`), creates buckets (`releases`, `ci-artifacts` with 90-day lifecycle, `keys`). |
| 6 | **Security** | 1–2 min | Hardens SSH (no root login, max 3 auth tries, no X11 forwarding, group-restricted access), enables fail2ban, optionally generates a GPG Ed25519 release signing key, creates daily backup cron template. |
| 7 | **Wrappers** | < 1 min | Installs shell commands (`dev-fw`, `dev-desktop`, `dev-yocto`, `setup-gerrit-hook`) to `/usr/local/bin/`, generates `ONBOARDING.md` for developers. |

All phases are **idempotent** — running a phase twice skips what's already done (existing users, existing Docker install, existing secrets) and updates the rest.

---

## Dev Container Images

| Image | Target | Key contents | Size |
|-------|--------|-------------|------|
| `fw-build:1.0` | ARM firmware | `gcc-arm-none-eabi`, `gdb-multiarch`, `openocd`, `stlink-tools`, CMake, Ninja | ~800 MB |
| `desktop-build:1.0` | Desktop apps | GCC, Clang, `clang-format`, `clang-tidy`, CMake, Ninja, `pkg-config`, OpenSSL dev | ~600 MB |
| `yocto-build:1.0` | Embedded Linux | Full Yocto host dependencies (Scarthgap/Styhead compatible), pre-configured shared sstate-cache paths | ~700 MB |
| `ci-signer:1.0` | Release signing | GPG, zip/tar/xz tools, `cyclonedx-bom` (SBOM generation), jq, curl | ~300 MB |

**Image rules:**
- Always use pinned version tags (`:1.0`, `:1.1`) — never `:latest`
- Toolchain changes require a Jira ticket and a new image version
- Dockerfiles live in `/opt/production-chain/images/` — version them in Git
- Release notes record the Docker image digest used for traceability

**Rebuilding images:**
```bash
# Edit the Dockerfile
sudo nano /opt/production-chain/images/Dockerfile.fw

# Build with new version
sudo docker build -t fw-build:1.1 \
  -f /opt/production-chain/images/Dockerfile.fw \
  /opt/production-chain/images/

# Update wrapper scripts to reference :1.1
# Keep old image until all devs confirm
```

---

## Services

All services run as a Docker Compose stack managed by systemd (`production-chain.service`). They start automatically on boot.

| Service | Image | Ports | Data directory | Purpose |
|---------|-------|-------|----------------|---------|
| **Gerrit** | `gerritcodereview/gerrit:3.10` | 8080 (HTTP), 29418 (SSH) | `/srv/gerrit/` | Code review with mandatory approvals, CI gating, Jira key enforcement |
| **Jenkins** | `jenkins/jenkins:lts-jdk17` | 8090 (HTTP), 50000 (agent) | `/srv/jenkins/` | CI/CD: build, test, package, sign, publish. Has Docker socket access for building inside containers. |
| **MinIO** | `minio/minio:latest` | 9000 (API), 9001 (console) | `/srv/artifacts/` | S3-compatible artifact store. Buckets: `releases`, `ci-artifacts`, `keys` |
| **PostgreSQL** | `postgres:16-alpine` | Internal only | `/srv/postgres/` | Gerrit backend database |

**Managing services:**
```bash
# Status
docker compose -f /opt/production-chain/docker-compose.yml ps

# Logs
docker compose -f /opt/production-chain/docker-compose.yml logs --tail 50 gerrit

# Restart a single service
docker compose -f /opt/production-chain/docker-compose.yml restart jenkins

# Stop/start everything
sudo systemctl stop production-chain
sudo systemctl start production-chain
```

**Initial setup:**
- **Gerrit** starts with `DEVELOPMENT_BECOME_ANY_ACCOUNT` auth (any username, no password). Switch to HTTP or LDAP before production use.
- **Jenkins** initial admin password: `docker compose exec jenkins cat /var/jenkins_home/secrets/initialAdminPassword`
- **MinIO** password stored in `/opt/production-chain/secrets/minio_pass.txt`

---

## Wrapper Scripts

Installed to `/usr/local/bin/` — available to all developers.

### `dev-fw` — Firmware build shell

```bash
cd ~/my-firmware-project
dev-fw
# Now inside fw-build:1.0 container
arm-none-eabi-gcc --version
cmake -B build -G Ninja
ninja -C build
ninja -C build test
exit
```

Mounts current directory to `/workspace`. Passes through USB devices (`/dev/bus/usb`) for JTAG/SWD debugging with OpenOCD or GDB.

### `dev-desktop` — Desktop build shell

```bash
cd ~/my-desktop-app
dev-desktop
# Now inside desktop-build:1.0 container
cmake -B build -G Ninja
ninja -C build
exit
```

### `dev-yocto` — Yocto build shell

```bash
cd ~/my-yocto-layer
dev-yocto
# Now inside yocto-build:1.0 container
source oe-init-build-env
source ~/.yocto-env              # Applies shared sstate + downloads paths
bitbake core-image-minimal
exit
```

Mounts shared sstate-cache (`/srv/yocto-cache/sstate`) and downloads (`/srv/yocto-cache/downloads`) so builds across developers and CI share cached artifacts. Per-developer build temp goes to `/srv/builds/<username>/yocto-tmp`.

### `setup-gerrit-hook` — Install Gerrit commit-msg hook

```bash
cd ~/my-project
setup-gerrit-hook 192.168.1.100
# Installs .git/hooks/commit-msg — adds Change-Id to every commit
```

---

## Developer Onboarding

Time: ~10 minutes per developer. Full walkthrough in `setup-guide.html` → tab 5.

```bash
# 1. SSH in (admin sets password first: sudo passwd dev-alice)
ssh dev-alice@MACHINE_IP

# 2. Git config
git config --global user.name "Alice Smith"
git config --global user.email "alice@company.com"

# 3. Add SSH key to Gerrit
#    http://MACHINE_IP:8080 → Settings → SSH Keys → paste public key

# 4. Clone a project
git clone ssh://dev-alice@MACHINE_IP:29418/my-firmware
cd my-firmware

# 5. Install Gerrit commit-msg hook
setup-gerrit-hook MACHINE_IP

# 6. Verify dev containers work
dev-fw                           # should drop into build shell
arm-none-eabi-gcc --version      # should print version
exit
```

---

## Daily Workflow

```
Developer workstation
    │
    ├── SSH into machine
    ├── dev-fw / dev-desktop / dev-yocto
    ├── Code, build, test inside container
    ├── Exit container
    ├── git commit (auto: Change-Id added by hook)
    └── git push origin HEAD:refs/for/main
              │
              ▼
         Gerrit (code review)
              │
              ├── Jenkins CI triggered automatically
              │     ├── Build inside pinned Docker image
              │     ├── Run tests
              │     └── Vote: Verified +1 or -1
              │
              ├── Reviewer approves: Code-Review +2
              └── Merge
                    │
                    ▼
              Jenkins release pipeline
                    ├── Clean build
                    ├── Full test suite
                    ├── Package (ZIP/TAR)
                    ├── Generate checksums (SHA-256)
                    ├── GPG sign
                    ├── Generate SBOM (CycloneDX)
                    └── Upload to MinIO (releases bucket)
```

**Commit message format:**
```
PROJ-317 [FW]: Fix boot CRC validation

The CRC check was using the wrong polynomial for the backup
partition table. This caused boot failures when the primary
partition was corrupted.

Change-Id: I1234567890abcdef...   ← auto-added by hook
```

---

## VS Code Devcontainers

Templates are pre-generated in `/opt/production-chain/devcontainer-templates/`.

```bash
# Copy into your project
cp -r /opt/production-chain/devcontainer-templates/firmware/.devcontainer ~/my-firmware/

# Open in VS Code (needs Remote-SSH + Dev Containers extensions)
# VS Code will prompt: "Reopen in Container" → click yes
```

Each template includes pre-configured VS Code extensions:
- **Firmware:** C/C++ tools, CMake Tools, Cortex-Debug
- **Desktop:** C/C++ tools, CMake Tools, clangd, LLDB debugger
- **Yocto:** BitBake language support, Python

---

## Disk Layout

All service data lives under `SRV_ROOT` (default `/srv`):

```
/srv/
├── builds/                     Per-developer build dirs
│   ├── dev-alice/
│   └── dev-bob/
├── yocto-cache/                Shared across all devs + CI
│   ├── sstate/                 Yocto shared state cache
│   └── downloads/              Yocto source downloads
├── gerrit/                     Gerrit data
│   ├── etc/                    Config files
│   └── git/                    Git repositories (BACK THIS UP)
├── jenkins/                    Jenkins home
├── artifacts/                  MinIO data (release archives)
├── postgres/                   PostgreSQL data
└── docker-data/                Docker images, layers, volumes
```

**Size guidance:**

| Path | Expected size | Speed requirement |
|------|--------------|-------------------|
| `/srv/builds` | 500 GB+ | NVMe (fastest disk) |
| `/srv/yocto-cache` | 200 GB | SSD or HDD |
| `/srv/docker-data` | 100 GB | SSD |
| `/srv/gerrit` | 50 GB | SSD |
| `/srv/jenkins` | 100 GB | SSD |
| `/srv/artifacts` | 100 GB+ | HDD OK |

If you only have one disk, everything goes on root — it works fine. Split to separate disks later if needed.

---

## Network & Ports

| Port | Service | Protocol | Opened in UFW |
|------|---------|----------|---------------|
| 22 | SSH | TCP | ✓ |
| 8080 | Gerrit HTTP | TCP | ✓ |
| 29418 | Gerrit SSH (Git) | TCP | ✓ |
| 8090 | Jenkins HTTP | TCP | ✓ |
| 9000 | MinIO API | TCP | ✓ |
| 9001 | MinIO Console | TCP | ✓ |
| 50000 | Jenkins agent | TCP | Internal only |

All other incoming traffic is denied by default. Outgoing is unrestricted (needed for Docker image pulls, Yocto source fetching).

---

## Backups

Phase 6 creates `/etc/cron.daily/backup-production-chain`. **You must edit the destination:**

```bash
sudo nano /etc/cron.daily/backup-production-chain
# Change DEST="/mnt/backup/production-chain" to your NAS/external drive
```

**What gets backed up:**

| Data | Priority | Can you rebuild it? | Backup method |
|------|----------|-------------------|---------------|
| `/srv/gerrit/git` | **CRITICAL** | No — your code history | rsync (daily) |
| `/srv/artifacts` | **CRITICAL** | Technically, but painful | rsync (daily) |
| `/opt/production-chain/secrets` | **CRITICAL** | No — GPG key, DB passwords | file copy (daily) |
| `/srv/jenkins/jobs` | High | Slow to recreate manually | rsync (daily) |
| PostgreSQL | High | Gerrit accounts, project config | `pg_dump` (daily, 7-day retention) |
| `/srv/yocto-cache` | Low | Yes — it's a cache | Not backed up |
| `/srv/builds` | Low | Yes — ephemeral build artifacts | Not backed up |

---

## Maintenance

### Adding a developer

```bash
# 1. Add to setup.conf
#    DEV_USERS="dev-alice dev-bob dev-carol"

# 2. Re-run phase 1 (creates user, build dir, group membership)
sudo ./setup.sh 1

# 3. Set password
sudo passwd dev-carol

# 4. Have them follow the onboarding steps
```

### Updating dev images

```bash
# Edit the Dockerfile
sudo nano /opt/production-chain/images/Dockerfile.fw

# Build with new version
sudo docker build -t fw-build:1.1 \
  -f /opt/production-chain/images/Dockerfile.fw \
  /opt/production-chain/images/

# Update wrapper scripts and devcontainer templates to :1.1
# Keep old image until all devs confirm the new one works
```

### Updating services

```bash
# Edit image versions in docker-compose.yml if needed
cd /opt/production-chain
sudo docker compose pull
sudo docker compose up -d
sudo docker compose logs --tail 50    # Check for issues
```

> **Always back up before upgrading Gerrit.** Major version upgrades can require database migrations.

### Disk cleanup

```bash
# Docker system cleanup (dangling images, stopped containers, build cache)
docker system prune -af --volumes

# Check per-developer build sizes
du -sh /srv/builds/*/

# CI artifacts auto-expire after 90 days, but verify
mc ls local/ci-artifacts/ --recursive | head -20
```

### Switching Gerrit auth to production mode

The installer sets `DEVELOPMENT_BECOME_ANY_ACCOUNT` for easy initial setup. Before going to production:

```bash
# 1. Edit Gerrit config
sudo nano /srv/gerrit/etc/gerrit.config
# Change [auth] type = DEVELOPMENT_BECOME_ANY_ACCOUNT
# To:    [auth] type = HTTP   (or LDAP, OAuth, etc.)

# 2. Restart Gerrit
docker compose -f /opt/production-chain/docker-compose.yml restart gerrit
```

---

## Scaling & Exit Plan

### When to split the machine

Watch for these signals:

- **Yocto builds during work hours slow everyone** — devs and Jenkins fight for CPU/RAM
- **Disk consistently > 80%** and pruning isn't enough
- **Team grows past 5** — too many concurrent builds
- **Uptime requirements increase** — a dev rebooting kills Gerrit/Jenkins for everyone

### How to split

The Docker-based architecture makes migration straightforward:

```bash
# On old machine
cd /opt/production-chain
docker compose down

# Copy data to new machine
rsync -a /srv/ newmachine:/srv/
rsync -a /opt/production-chain/ newmachine:/opt/production-chain/

# On new machine
docker compose up -d
```

Typical split migration: an afternoon, not a week. Services and dev environments can be moved to different machines independently.

---

## Troubleshooting

| Problem | Cause | Fix |
|---------|-------|-----|
| `setup.sh` fails at `apt-get update` | No internet or DNS issue | Check connectivity: `dig google.com`. Check proxy if corporate. |
| Docker image build hangs | DNS inside Docker broken | Add `"dns": ["8.8.8.8"]` to `/etc/docker/daemon.json`, restart Docker. |
| Permission denied on files in container | UID mismatch host/container | Wrappers pass `--user $(id -u):$(id -g)`. If UID ≠ 1000, rebuild with `--build-arg UID=$(id -u)`. |
| USB probe not visible in container | Device not passed through | Check `/dev/bus/usb` bind mount. Check udev rules: `ls -la /dev/bus/usb/*/*`. May need container restart after hot-plug. |
| Gerrit "Internal Server Error" | Database connection failed | `docker compose logs postgres`. Verify password in `/srv/gerrit/etc/secure.config`. |
| Jenkins can't talk to Docker | Socket permissions | Check `group_add` GID in compose matches host's docker group: `getent group docker`. |
| Yocto builds slow in container | Overlay filesystem I/O penalty | Verify `TMPDIR`, `SSTATE_DIR`, `DL_DIR` are bind-mounted, not on overlay. |
| Services don't start on boot | systemd unit not enabled | `sudo systemctl enable production-chain` |
| `dev-fw` command not found | Phase 7 not run | `sudo ./setup.sh 7` |
| Yocto sstate-cache not shared | Permissions wrong | `chown -R root:developers /srv/yocto-cache && chmod -R 2775 /srv/yocto-cache` |
| MinIO console unreachable | Port taken or password empty | Check `ss -tlnp \| grep 9001`. Verify MINIO_ROOT_PASSWORD in compose. |
| Gerrit SSH clone fails | SSH key not added to Gerrit | Gerrit UI → Settings → SSH Keys → paste public key. |

Full troubleshooting tables with more scenarios in `setup-guide.html` → tab 7.

---

## Documentation

Open `index.html` in a browser for the landing page, or navigate directly:

| Document | Content |
|----------|---------|
| `production-chain.html` | **The "what and why"** — 7 tabs: Rules & policy. Specs & requirements traceability (Jira fields, coverage tracking, verification matrix). Git workflow & branching strategy. CI pipeline (build stages, Docker images, test gates, coverage thresholds). Packaging format (archive structure, checksums, GPG signatures, SBOM). Security (key management, signing, verification steps). Operations (retention policy, rollback procedure, OTA integration, manufacturer delivery). |
| `setup-guide.html` | **The "how"** — 7 tabs: Prerequisites (hardware sizing, OS install). Configuration reference (every `setup.conf` setting). Running the installer (per-phase breakdown, what to expect). Verification (automated checks + manual checklist). Developer onboarding (step-by-step first day). Maintenance (adding users, updating images, disk cleanup, backups). Troubleshooting (failure tables for every phase and component). |

Both docs support **6 color themes** — Midnight (default dark), Daylight (light), Solarized (warm dark), Terminal (green-on-black), Nord (arctic), Paper (warm light) — switchable via dots in the header. Theme choice persists across all pages via localStorage.

---

## License

Internal use. Adapt to your project.
