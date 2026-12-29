# Gecko Platform Installation Script

## TL;DR - Quick Start

```bash
# As root (Alpine Linux or any system without sudo)
curl -sSL https://raw.githubusercontent.com/dolusoft/gecko-setup/refs/heads/main/gecko-setup.sh | sh

# With sudo (Ubuntu/Debian/RHEL)
curl -sSL https://raw.githubusercontent.com/dolusoft/gecko-setup/refs/heads/main/gecko-setup.sh | sudo sh
```

The script asks for a Docker Hub access token (the Gecko images are private) and three
passwords. Each password must:
- Be at least 12 characters
- Contain uppercase, lowercase, numbers, and special characters
- For the first one, `SERVICE_PASSWORD`: use only letters, digits and `- _ . ~ !`
- Be confirmed by entering twice

Installation takes ~10-15 minutes.

---

## Overview

A curl-installable shell script that deploys the Gecko platform - a high-throughput syslog data processing system with microservices architecture. The script automatically downloads itself for interactive execution, prompts for passwords with validation, installs all dependencies, and configures services.

---

## Target Environment

| Requirement | Specification |
|-------------|---------------|
| **OS** | Ubuntu 22.04+ / Debian 12+ / RHEL 8+ / Alpine Linux 3.18+ |
| **Architecture** | x86_64 (amd64) |
| **RAM** | 16 GB+ recommended |
| **CPU** | 8+ cores recommended |
| **Disk** | 100 GB+ SSD recommended |

**Note:** The script does not enforce resource requirements. Ensure your system meets the recommended specifications for optimal performance.

---

## System Dependencies

| Package | Purpose | Required |
|---------|---------|----------|
| **Docker Engine** | Container runtime for running all Gecko services (v24.0+) | Yes |
| **Docker Compose** | Multi-container orchestration for infrastructure and application stacks (v2.20+ plugin) | Yes |
| **Ansible** | Encrypts the .env file containing sensitive passwords using ansible-vault | Recommended |

**Note:** If Ansible installation fails, the script will continue with an unencrypted .env file and warn the user about security implications.

---

## File Server Setup

The installation server hosts all setup files over plain HTTP on port 80. The server runs nginx on Alpine Linux.

### Initial Setup (one-time)

```bash
apk add nginx

# Write nginx config
cat > /etc/nginx/http.d/setup.conf << 'EOF'
server {
    listen 80;
    root /root/SetupFiles;
    autoindex on;

    location / {
        try_files $uri $uri/ =404;
    }
}
EOF

# Remove default site and allow nginx to read /root
rm /etc/nginx/http.d/default.conf
chmod o+x /root

# Start and enable on boot
rc-service nginx start
rc-update add nginx default
```

Place all files under `/root/SetupFiles/` matching the structure below.

---

## Source Files Structure

All files are hosted on the installation server and downloaded via curl during setup:

```
Hosted files:
├── gecko-setup.sh                     # Main installation script
├── config/
│   ├── users.xml                      # ClickHouse user config
│   ├── log-retention.xml              # ClickHouse log TTL (1 day)
│   ├── otel-collector-config.yml      # OTEL routing config
│   ├── nginx.conf                     # nginx-lb UDP load balancer config (syslog 514)
│   ├── start-gecko.sh                 # Starts Gecko in the right order
│   ├── postgres/
│   │   └── backup.sh                  # Daily PostgreSQL backup, and restore
│   ├── ldap/
│   │   ├── bootstrap.ldif             # OpenLDAP OUs (hotspot-users, local-users, local-groups); no users
│   │   ├── render-ldif.sh             # Renders bootstrap.ldif for bootstrap-init.sh (manual, not run by compose)
│   │   └── bootstrap-init.sh          # ldapadd of the rendered LDIF (manual, not run by compose)
│   └── radius/
│       ├── clients.conf               # FreeRADIUS NAS client definitions
│       ├── entrypoint.sh             # Substitutes SHARED_PASSWORD into clients.conf at startup
│       ├── mods-enabled/
│       │   └── rest.conf             # REST module proxying auth to hotspotapi
│       └── sites-enabled/
│           └── default               # Default virtual server (auth/acct on 1812/1813)
├── mongo-to-postgres.sh               # Moves an existing install from MongoDB to PostgreSQL
├── docker-infra-compose.yml           # Infrastructure services
└── docker-gecko-compose.yml           # Application services
```

---

## Target Installation Structure

```
/opt/gecko/
├── .env                               # Encrypted with ansible-vault (hidden)
├── docker-infra-compose.yml
├── docker-gecko-compose.yml
├── config/
│   ├── users.xml
│   ├── log-retention.xml
│   ├── otel-collector-config.yml
│   ├── nginx.conf
│   ├── start-gecko.sh
│   ├── postgres/
│   │   └── backup.sh
│   ├── ldap/
│   │   ├── bootstrap.ldif
│   │   ├── render-ldif.sh
│   │   └── bootstrap-init.sh
│   └── radius/
│       ├── clients.conf
│       ├── entrypoint.sh
│       ├── mods-enabled/
│       │   └── rest.conf
│       └── sites-enabled/
│           └── default
└── logs/
    └── install.log
```

**Notes:**
- The `.env` file contains passwords and is encrypted with ansible-vault
- Hidden files (starting with `.`) can be viewed with: `ls -la /opt/gecko/`
- You need your vault password to view/edit encrypted config or uninstall
- Docker Compose automatically reads `.env` when starting services (must be decrypted first)

---

## Environment Variables

Prompted during installation:

```bash
# Docker Hub (private dolusoftcomp/* images; ManagerApi and Updater use them too)
DOCKERHUB_USERNAME=dolusoftcomp   # --dockerhub-username, default dolusoftcomp
DOCKERHUB_TOKEN=<prompted>        # --dockerhub-token

# Security (prompted during install)
SERVICE_PASSWORD=<prompted>    # Database and MinIO password (MongoDB, PostgreSQL, ClickHouse, Redis, MinIO)
SHARED_PASSWORD=<prompted>     # Cryptography and inter-service authentication
DATA_ENCRYPTION_KEY=<generated> # Encrypts the secrets stored in the database (32 random bytes, Base64)

# Kafka
KAFKA_EXTERNAL_HOST=<detected> # This host's address; --kafka-external-host overrides
```

All of these can also be given as environment variables of the same name instead of
options, which keeps them out of the process list and shell history.

**Password Prompts (in order):**
1. **SERVICE_PASSWORD**: Used for database authentication (MongoDB, PostgreSQL, ClickHouse, Redis) and as MinIO's root password
2. **SHARED_PASSWORD**: Used for all cryptographic operations and inter-service authentication. Required: outside Development a backend service whose `SHARED_PASSWORD` is missing or empty stops at startup.
3. **VAULT_PASSWORD** (prompted at end): Master password to encrypt/decrypt the .env file using ansible-vault

**DATA_ENCRYPTION_KEY** is not prompted: the script generates it, and keeps the one in an existing
`.env` when it runs again. It encrypts the secrets stored in the database (SMTP, LDAP and storage
adapter passwords, certificates). Keep a copy apart from the database backup: without it those
secrets cannot be read. `docker-gecko-compose.yml` refuses to run without it; a service that runs without
it all the same keeps encrypting with `SHARED_PASSWORD` and logs a warning. The script stops when a given
`DATA_ENCRYPTION_KEY` differs from the one in `.env`: see
[Replacing the Data Encryption Key](#replacing-the-data-encryption-key).

**Registry Auth:** All images come from Docker Hub; there is no internal registry. The
script contains no credentials: the Docker Hub token is given at install time
(`--dockerhub-token`, `DOCKERHUB_TOKEN` or the prompt) and written to `.env`.

**Security:** The .env file is encrypted using ansible-vault at the end of installation to protect sensitive passwords at rest. You will need to remember your vault password to view/edit the configuration or uninstall. The vault password is never stored on disk. If Ansible is unavailable, the installation continues with an unencrypted .env file with a security warning.

---

## Deployment Architecture

Infrastructure and application services run as two separate compose stacks sharing a common Docker network.

```
┌─────────────────────────────────────────────────────────────────┐
│                     Docker Network                              │
│                   172.20.0.0/16 (bridge)                        │
├─────────────────────────────────────────────────────────────────┤
│                                                                 │
│  ┌─────────────────────────────────────────────────────────┐    │
│  │            INFRASTRUCTURE (docker-infra-compose)        │    │
│  │                                                         │    │
│  │  kafka-controller ─┬─ kafka-1                           │    │
│  │                    └─ kafka-2                           │    │
│  │                                                         │    │
│  │  clickhouse  mongodb  postgresql  redis  minio          │    │
│  │                                                         │    │
│  │  otelcollector    chromadb                              │    │
│  └─────────────────────────────────────────────────────────┘    │
│                            │                                    │
│                            ▼                                    │
│  ┌─────────────────────────────────────────────────────────┐    │
│  │            APPLICATION (docker-gecko-compose)           │    │
│  │                                                         │    │
│  │  frontend ── gatewayapi ── coreapi                      │    │
│  │                              │                          │    │
│  │  ┌───────────────────────────┼───────────────────────┐  │    │
│  │  │                           │                       │  │    │
│  │  identityapi  layoutapi  collectorapi  senderapi     │  │    │
│  │  reportapi    alertapi   managerapi    updater       │  │    │
│  │  │                                                   │  │    │
│  │  filtering-engine  alert-notifier                    │  │    │
│  │  │                                                   │  │    │
│  │  listener ── preprocessor ── sinker                  │  │    │
│  │  │                                                   │  │    │
│  │  signexporter    filetransfer    docs                │  │    │
│  │  │                                                   │  │    │
│  │  agenthub                                            │  │    │
│  └─────────────────────────────────────────────────────────┘    │
│                                                                 │
└─────────────────────────────────────────────────────────────────┘
```

**Startup Order:**
1. `docker-infra-compose.yml` - Infrastructure must be healthy first
2. `docker-gecko-compose.yml` - Application services depend on infrastructure

---

## Infrastructure Layer

| Service | Image | Ports | Resources |
|---------|-------|-------|-----------|
| kafka-controller | apache/kafka:3.9.1 | 39093 | 0.5 CPU, 700M |
| kafka-1 | apache/kafka:3.9.1 | 19092, 19093 | 1.0 CPU, 1G |
| kafka-2 | apache/kafka:3.9.1 | 29092, 29093 | 1.0 CPU, 1G |
| clickhouse | clickhouse:25.1 | 8124, 9001 | 8.0 CPU, 8G |
| mongodb | mongo:7.0.14 | 27018 | 0.6 CPU, 200M |
| postgresql | postgres:17.12-alpine3.25 | internal | 2.0 CPU, 2G (HDD variants: 1.0 CPU, 1G), `max_connections=300` |
| postgres-backup | postgres:17.12-alpine3.25 | - | 0.5 CPU, 256M |
| redis | redis/redis-stack-server:7.4.0-v5 | 6380 | 0.6 CPU, 500M |
| minio | minio/minio:RELEASE.2025-04-22 | 9002, 9003 | 2.0 CPU, 2G |
| otelcollector | otel/opentelemetry-collector-contrib:0.126.0 | 4317 | 0.3 CPU, 150M |
| chromadb | chromadb/chroma:1.0.9 | 8000 | 0.2 CPU, 50M |

---

## Application Layer

| Service | Purpose | Ports | Resources |
|---------|---------|-------|-----------|
| frontend | Web UI (Nginx/HTTPS) | 443, 24678 | 0.3 CPU, 150M |
| docs | Documentation UI | 3015 | 0.3 CPU, 30M |
| gatewayapi | YARP API Gateway | internal | 0.2 CPU, 80M |
| coreapi | Central Config | internal | 0.2 CPU, 256M |
| identityapi | Authentication | internal | 0.2 CPU, 80M |
| collectorapi | Data Collection | internal | 0.4 CPU, 400M |
| senderapi | Outbound Data | internal | 0.2 CPU, 80M |
| reportapi | Reporting | internal | 0.2 CPU, 80M |
| alertapi | Alert Management | internal | 0.2 CPU, 80M |
| layoutapi | UI Layout | internal | 0.2 CPU, 80M |
| filtering-engine | Real-time Filter | internal | 2.0 CPU, 2G |
| alert-notifier | Notifications | internal | 0.2 CPU, 100M |
| managerapi | System Mgmt | internal | 0.3 CPU, 200M |
| updater | Auto-update | internal | 0.2 CPU, 80M |
| listener | Syslog UDP | 514/udp, 515/udp | 1.0 CPU, 100M |
| preprocessor | Data Preprocessing | internal | 2.0 CPU, 2G |
| sinker | ClickHouse Writer | internal | 2.0 CPU, 4G |
| signexporter | Signature Export | internal | 1.0 CPU, 200M |
| filetransfer | File Transfer | internal | 1.5 CPU, 800M |
| agenthub | Gecko agent data and management | 4427, 4419, 4420 | 1.0 CPU, 1G |

---

## Installation Flow

```
┌─────────────────────────────────────────────────────────────────┐
│                    PHASE 1: PREREQUISITES                       │
├─────────────────────────────────────────────────────────────────┤
│  • Verify root/sudo privileges                                  │
│  • Detect OS (Ubuntu/Debian/RHEL/Rocky/Alpine)                  │
│  • Check OS is supported (warn and prompt if unknown)           │
│  • Sync system clock via NTP (required for TLS, Kafka, MongoDB) │
│  • Check for port conflicts                                     │
└─────────────────────────────────────────────────────────────────┘
                              │
                              ▼
┌─────────────────────────────────────────────────────────────────┐
│                 PHASE 2: INSTALL DEPENDENCIES                   │
├─────────────────────────────────────────────────────────────────┤
│  • Update package repositories (3 retries with 5s delay)        │
│    - On failure: Abort installation (critical dependency)       │
│  • Install Docker Engine + Compose plugin (container runtime)   │
│    - Explain: Required for running Gecko services               │
│    - On failure: Abort installation (critical dependency)       │
│  • Configure Docker log rotation (json-file, 10m × 10 files)    │
│    - Writes /etc/docker/daemon.json                             │
│    - Detects existing config and prompts before overwriting     │
│    - Reloads Docker daemon so settings take effect immediately  │
│  • Install Ansible (for encrypting .env)                        │
│    - Explain: Secures passwords in config file                  │
│    - On failure: Warn user, offer to continue without           │
│  • Enable & start Docker service                                │
│  • Add user to docker group                                     │
└─────────────────────────────────────────────────────────────────┘
                              │
                              ▼
┌─────────────────────────────────────────────────────────────────┐
│                 PHASE 3: KERNEL TUNING                          │
├─────────────────────────────────────────────────────────────────┤
│  • vm.max_map_count = 262144 (ClickHouse)                       │
│  • net.core.somaxconn = 65535                                   │
│  • net.ipv4.tcp_max_syn_backlog = 65535                         │
│  • fs.file-max = 2097152                                        │
│  • net.core.rmem_max = 134217728 (syslog UDP)                   │
│  • Apply via sysctl                                             │
└─────────────────────────────────────────────────────────────────┘
                              │
                              ▼
┌─────────────────────────────────────────────────────────────────┐
│               PHASE 4: SETUP DIRECTORIES & FILES                │
├─────────────────────────────────────────────────────────────────┤
│  • Create /opt/gecko/{config,logs}                              │
│  • Download config files (users.xml, log-retention.xml, etc.)   │
│  • Download compose files from hosting server                   │
│  • Set permissions (755 dirs, 644 files)                        │
└─────────────────────────────────────────────────────────────────┘
                              │
                              ▼
┌─────────────────────────────────────────────────────────────────┐
│               PHASE 5: CONFIGURE ENVIRONMENT                    │
├─────────────────────────────────────────────────────────────────┤
│  • Get SERVICE_PASSWORD (MongoDB, PostgreSQL, ClickHouse, Redis)│
│  • Get SHARED_PASSWORD (for cryptography & auth)                │
│  • Generate DATA_ENCRYPTION_KEY (kept if .env already has one)  │
│  • Get Docker Hub token, detect KAFKA_EXTERNAL_HOST             │
│  • Validate password strength (also for options/env variables)  │
│  • Create .env (Docker Hub credentials, passwords, Kafka host)  │
└─────────────────────────────────────────────────────────────────┘
                              │
                              ▼
┌─────────────────────────────────────────────────────────────────┐
│                 PHASE 6: DOCKER LOGIN                           │
├─────────────────────────────────────────────────────────────────┤
│  • Login to Docker Hub with the given token                     │
│  • Required before infra: minio/mc images are private too       │
└─────────────────────────────────────────────────────────────────┘
                              │
                              ▼
┌─────────────────────────────────────────────────────────────────┐
│              PHASE 7: START INFRASTRUCTURE                      │
├─────────────────────────────────────────────────────────────────┤
│  • Verify .env file exists and contains SERVICE_PASSWORD        │
│  • Test Docker Compose can read environment variables           │
│  • docker compose -f docker-infra-compose.yml pull              │
│  • docker compose -f docker-infra-compose.yml up -d             │
│  • Wait for services (timeout: 5 minutes)                       │
│  • Stop if PostgreSQL is not healthy or refuses the password    │
└─────────────────────────────────────────────────────────────────┘
                              │
                              ▼
┌─────────────────────────────────────────────────────────────────┐
│              PHASE 8: START APPLICATION                         │
├─────────────────────────────────────────────────────────────────┤
│  • docker compose -f docker-gecko-compose.yml pull              │
│  • docker compose -f docker-gecko-compose.yml up -d             │
│  • Wait for health checks:                                      │
│    ├─ coreapi (/healthz)                                        │
│    ├─ identityapi (/healthz)                                    │
│    ├─ alertapi (/healthz)                                       │
│    └─ frontend (HTTPS /nginx_status)                            │
│  • Timeout: 5 minutes                                           │
└─────────────────────────────────────────────────────────────────┘
                              │
                              ▼
┌─────────────────────────────────────────────────────────────────┐
│                  PHASE 9: POST-INSTALL                          │
├─────────────────────────────────────────────────────────────────┤
│  • Prompt 3: VAULT_PASSWORD (for ansible-vault encryption)      │
│    - Explain: Master password to encrypt/decrypt .env           │
│    - Warn: Must remember - needed for config edits & uninstall  │
│    - Security: Password is NEVER stored on disk                 │
│  • Encrypt .env with ansible-vault (if Ansible available)       │
│  • Display summary with Docker Compose management commands      │
│  • Save install log                                             │
│  • Note: No systemd/OpenRC service created (use Docker Compose) │
└─────────────────────────────────────────────────────────────────┘
```

---

## Quick Start

### Installation

Simply run this command:

```bash
# As root (Alpine Linux or any system without sudo)
curl -sSL https://raw.githubusercontent.com/dolusoft/gecko-setup/refs/heads/main/gecko-setup.sh | sh

# With sudo (Ubuntu/Debian/RHEL)
curl -sSL https://raw.githubusercontent.com/dolusoft/gecko-setup/refs/heads/main/gecko-setup.sh | sudo sh
```

The script will:
- Automatically download itself for interactive execution
- Prompt you for three passwords (explained below)
- Install and configure all services
- Clean up after completion

### Passwords You'll Need

The installer will prompt for three passwords:

1. **SERVICE_PASSWORD**: Database authentication (MongoDB, ClickHouse, Redis) and MinIO's root password
2. **SHARED_PASSWORD**: Cryptographic operations and inter-service authentication
3. **VAULT_PASSWORD**: Master password to encrypt/decrypt the configuration file

**Password Requirements:**
- Minimum 12 characters
- At least one uppercase letter (A-Z)
- At least one lowercase letter (a-z)
- At least one number (0-9)
- At least one special character. `SERVICE_PASSWORD` may contain only `- _ . ~ !` besides letters and digits, because it
  becomes part of connection strings and URLs; the services stop at start with any other character
- You will be asked to confirm each password by entering it twice

### Test with Dry Run

To preview what the script will do without making changes:

```bash
curl -sSL https://raw.githubusercontent.com/dolusoft/gecko-setup/refs/heads/main/gecko-setup.sh | sudo sh -s -- --dry-run
```

### What Happens During Installation

The script will:
1. Check prerequisites (root access, OS compatibility, NTP time sync, port availability)
2. Install Docker, configure log rotation, and install Ansible (if not present)
3. Apply kernel tuning for optimal performance
4. Download configuration files from the server
5. Create environment configuration with your passwords
6. Start infrastructure services (Kafka, ClickHouse, MongoDB, Redis, MinIO)
7. Login to Docker Hub for private images
8. Start application services (APIs, frontend, data processors)
9. Encrypt configuration with ansible-vault
10. Display Docker Compose management commands

Total installation time: ~10-15 minutes (depending on download speeds)

**Note:** No systemd/OpenRC service is created. Gecko is managed entirely via Docker Compose.

---

## Command-Line Options

```
Secrets (optional - will prompt if not provided; also read from environment
variables of the same name, e.g. SERVICE_PASSWORD, DOCKERHUB_TOKEN):
  --service-password PW   Database password (MongoDB, ClickHouse, Redis)
  --shared-password PW    Cryptography and inter-service authentication
  --vault-password PW     Ansible vault password (for encrypting .env)
  --dockerhub-username U  Docker Hub user (default: dolusoftcomp)
  --dockerhub-token T     Docker Hub access token (read-only is enough)

Host:
  --kafka-external-host H Address Kafka advertises (default: auto-detected)

Installation Options:
  --install-dir DIR       Installation path (default: /opt/gecko)
  --skip-kernel           Skip sysctl tuning
  --skip-deps             Skip Docker/Ansible install
  --skip-encryption       Skip ansible-vault encryption of .env
  --infra-only            Infrastructure only (no app services)
  --enable-systemd        Create systemd/OpenRC service (not recommended)
  --dry-run               Preview without executing
  --uninstall             Remove installation
  --force                 Force installation (override warnings)
  -v, --verbose           Enable verbose output for debugging
  -h, --help              Show help
```

### Example with Options

```bash
# Non-interactive installation; secrets from the environment so they do not
# appear in the process list or shell history (run as root, or use sudo -E)
export SERVICE_PASSWORD SHARED_PASSWORD VAULT_PASSWORD DOCKERHUB_TOKEN   # set beforehand
curl -sSL https://raw.githubusercontent.com/dolusoft/gecko-setup/refs/heads/main/gecko-setup.sh | sh -s -- -y

# Infrastructure only
curl -sSL https://raw.githubusercontent.com/dolusoft/gecko-setup/refs/heads/main/gecko-setup.sh | sudo sh -s -- --infra-only

# Custom installation directory
curl -sSL https://raw.githubusercontent.com/dolusoft/gecko-setup/refs/heads/main/gecko-setup.sh | sudo sh -s -- --install-dir /opt/custom

# Verbose mode for debugging issues
curl -sSL https://raw.githubusercontent.com/dolusoft/gecko-setup/refs/heads/main/gecko-setup.sh | sudo sh -s -- --verbose
```

**Verbose mode** shows detailed debugging information including:
- .env file contents
- Docker Compose configuration validation
- MongoDB container environment variables
- Docker container status and details
- Health check progress with attempt numbers and elapsed time
- Container status for each service during health checks
- Container logs if health checks timeout

In `.env`, only values that are known to be harmless are shown.

Use `-v` or `--verbose` when troubleshooting authentication, configuration, or startup issues.

**`.env` can stay in plain text.** The installer leaves `$INSTALL_DIR/.env` unencrypted (mode `600`,
root only) and prints a warning in these cases:
- `-y` without `VAULT_PASSWORD` / `--vault-password` (non-interactive mode cannot prompt for it)
- `--skip-encryption`
- Ansible is not installed (`--skip-deps` on a host without it, or the install failed)

To encrypt it afterwards: `ansible-vault encrypt /opt/gecko/.env`.

---

## Firewall Rules Required

```bash
# Essential (must be open)
ufw allow 443/tcp      # Web UI (HTTPS)
ufw allow 514/udp      # Syslog receiver
ufw allow 515/udp      # Syslog receiver (alt)

# Only when Gecko agents are used
ufw allow 4427/tcp     # AgentHub: agent data
ufw allow 4419/tcp     # AgentHub: agent control and certificate renewal
ufw allow 4420/tcp     # AgentHub: agent enrollment

# Optional (admin/debug)
ufw allow 8124/tcp     # ClickHouse HTTP
```

The admin UIs (MinIO console/API 9002/9003, phpLDAPadmin 8080, kafka-ui 9080) listen
on 127.0.0.1 only (`ADMIN_BIND_ADDRESS`). Reach them over an SSH tunnel, e.g.
`ssh -L 9002:127.0.0.1:9002 user@gecko-host`.

### Outbound Connections

The installer connects out to:

| Destination | Port | Why | Skipped with |
|---|---|---|---|
| `raw.githubusercontent.com`, `github.com` (`codeload.github.com`) | 443/tcp | The script downloads itself again for interactive mode, then downloads this repository's archive (`config/` and compose files) | `BASE_URL` / `REPO_ARCHIVE_URL` pointing at an internal mirror |
| `pool.ntp.org`, `time.cloudflare.com`, `time.google.com`, `ntp.ubuntu.com` (tried in order) | 123/udp | Clock check and sync (TLS, Kafka and MongoDB need a correct clock). The install stops if none answers | `NTP_SERVERS="ntp.example.local"` to use an internal server |
| `download.docker.com` | 443/tcp | Docker CE packages (Ubuntu/Debian/RHEL) | `--skip-deps` |
| OS package mirrors | 80, 443/tcp | `ca-certificates`, `curl`, `gnupg`, `ansible`, `ntpdate`/`chrony` | `--skip-deps` |
| Docker Hub (`registry-1.docker.io`, `auth.docker.io`, `production.cloudflare.docker.com`) | 443/tcp | Image pulls; Gecko images are private (`DOCKERHUB_TOKEN`) | — |

The updater and managerapi containers also pull from Docker Hub after the install.

**Closed networks:** a fully offline install is not supported: the installer always runs
`docker login` against Docker Hub and `docker compose pull`, and stops if either fails. Allow Docker Hub
(and GitHub, unless mirrored) for the duration of the install. Everything else can stay internal:
install Docker and Ansible beforehand and run with `--skip-deps`, serve the script and repository
archive from an internal mirror (`BASE_URL`, `REPO_ARCHIVE_URL`), and set `NTP_SERVERS` to an internal
NTP server. The variables must reach the script: with `sudo`, use `sudo -E` or
`sudo env NTP_SERVERS=... sh`.

### LDAP Users

`config/ldap/bootstrap.ldif` creates the OUs only (`hotspot-users` with `temp`/`pms`/`captive`,
`local-users`, `local-groups`). The compose files do not load it; `render-ldif.sh` and
`bootstrap-init.sh` apply it by hand. No user account comes with an install. For a manual LDAP/RADIUS
test, create a user with its own password and delete it when done:

```bash
docker exec -i hotspot-openldap sh -c 'ldapadd -x -H ldap://localhost -D cn=admin,dc=gecko,dc=local -w "$LDAP_ADMIN_PASSWORD"' <<'EOF'
dn: uid=ldap-test,ou=captive,ou=hotspot-users,dc=gecko,dc=local
objectClass: inetOrgPerson
uid: ldap-test
cn: LDAP Test
sn: Test
EOF
docker exec -it hotspot-openldap sh -c 'ldappasswd -x -H ldap://localhost -D cn=admin,dc=gecko,dc=local -w "$LDAP_ADMIN_PASSWORD" -S uid=ldap-test,ou=captive,ou=hotspot-users,dc=gecko,dc=local'
# when done:
docker exec hotspot-openldap sh -c 'ldapdelete -x -H ldap://localhost -D cn=admin,dc=gecko,dc=local -w "$LDAP_ADMIN_PASSWORD" uid=ldap-test,ou=captive,ou=hotspot-users,dc=gecko,dc=local'
```

---

## AgentHub

`agenthub` receives logs and metrics from Gecko agents and manages them: enrollment, certificate renewal, the control stream and commands. Its REST API is reached through the gateway under `/api/v0/agenthub/`.

| Port | Used for | TLS |
|------|----------|-----|
| 4427 | Agent data (OTLP over gRPC) | TLS 1.3, client certificate required |
| 4419 | Agent control stream and certificate renewal | TLS 1.3, client certificate required |
| 4420 | Agent enrollment | TLS 1.3, server certificate only |

AgentHub needs two certificates from the certificate store (a third is optional, see below) and three Kafka topics. Until the certificates are set the container exits at start and Docker restarts it; this is expected on a new installation. The other services are not affected.

**1. Create the Kafka topics.** AgentHub does not create them.

```bash
docker exec kafka-1 /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka-1:9092 --create --if-not-exists --topic agent-logs --config max.message.bytes=8000000
docker exec kafka-1 /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka-1:9092 --create --if-not-exists --topic agent-metrics --config max.message.bytes=8000000
docker exec kafka-1 /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka-1:9092 --create --if-not-exists --topic agent-status
```

**2. Import the two certificates** into the certificate store (CoreApi, `POST /certificates/import-certificate`), each as a `.pfx`/`.p12` file that includes its private key:

- the **server certificate** the agents will see. Its names must match the address the agents connect to. If an intermediate CA issued it, export the file with the intermediate CA certificates (the "include all certificates in the certification path" option of the Windows export wizard, or `openssl pkcs12 -export -certfile <intermediates.pem>`). They are stored in the same entry and AgentHub sends them to the agents, which trust only the CA file they were installed with, normally the root. A chain may hold at most 6 intermediate CAs; a longer one is refused at import;
- the **agent CA**, a CA certificate. AgentHub signs agent certificates with it and trusts only certificates it issued. Use the same CA on every AgentHub instance, and keep it when reinstalling: agents enrolled under another CA must enroll again.

The agents verify the server certificate with one CA file, which they are given at installation and which AgentHub hands out at `GET /api/v0/agenthub/agent-ca`. By default that file is the agent CA, so the agent CA must also have issued the server certificate (directly, or through the intermediate CAs stored with it). When another CA issued the server certificate, for example the organisation's own CA, import that CA too:

- the **server CA** (optional), the CA certificate that issued the server certificate: the root, or an intermediate. Its private key is not needed, so a `.crt`/`.cer`/`.pem` file is enough. If it is the root and an intermediate CA issued the server certificate, the intermediates must be in the server certificate's entry, as described above.

Note the id of each certificate.

**3. Set the two ids** in AgentHub's stored configuration (component `agenthub`, CoreApi `PUT /config/agenthub/{section}`; the call replaces the whole section):

- section `Receiver`: `{"Port": 4427, "CertificateId": "<server certificate id>"}`
- section `AgentCa`: `{"CertificateId": "<agent CA id>"}`
- section `ServerCa`, only when a server CA was imported: `{"CertificateId": "<server CA id>"}`. Left empty, the agent CA is used.

The sections exist after AgentHub's first start attempt. Then restart the service:

```bash
docker compose --env-file .env -f docker-gecko-compose.yml restart agenthub
```

**4. Check.** `docker logs agenthub` shows `Deny-list loaded` and no start error, and `docker exec agenthub wget -qO- http://localhost:8080/healthz` answers with `"status":"Healthy"`. The log line `The receiver presents the server certificate <subject> with <n> more certificate(s) from its entry` tells what the agents are sent: `0` means the certificate alone. The line `Agents verify the server with the CA <subject> (<setting>)` names the CA that `GET /api/v0/agenthub/agent-ca` returns; install the agents with that file.

AgentHub checks at start that the server certificate chains to that CA and does not start when it does not; the log names both certificates and the setting to change. An installation whose server certificate comes from another CA, with the right CA file given to the agents by hand, therefore stops at its first start on a version that has the `ServerCa` section: import the server CA and set `ServerCa`, as above. Agents that are already installed keep working, because the CA they trust does not change.

A server certificate that was imported by a version that kept only the certificate itself has no intermediates in its entry. If an intermediate CA issued it, import the same `.pfx`/`.p12` again (it updates the entry with the same id) and restart `agenthub`.

Settings and certificates are read at start only, so every change needs a restart of `agenthub`.

---

## Health Check Endpoints

| Service | Check Method | Success |
|---------|--------------|---------|
| coreapi | `wget http://localhost:8080/healthz` | 200 |
| identityapi | `wget http://localhost:8080/healthz` | 200 |
| alertapi | `wget http://localhost:8080/healthz` | 200 |
| frontend | `curl -k https://localhost:443/nginx_status` | 200 |
| clickhouse | `wget http://localhost:8123/ping` | "Ok." |
| kafka-1/2 | `kafka-topics.sh --list` | exit 0 |
| redis | `redis-cli PING` | "PONG" |
| mongodb | `mongosh --eval "db.adminCommand('ping')"` | ok:1 |
| postgresql | `pg_isready -h 127.0.0.1 -U gecko -d gecko` | exit 0 |
| postgres-backup | `sh /backup.sh check` | exit 0 (a backup in the last 26 hours) |

---

## Service Management

Gecko is fully managed via Docker Compose. No systemd or OpenRC services are created by default.

**Note:** After a system reboot, you need to manually start services using Docker Compose commands below. Alternatively, use `--enable-systemd` during installation to create an auto-start service.

### View Services

```bash
cd /opt/gecko

# View all services status
docker compose -f docker-infra-compose.yml ps
docker compose -f docker-gecko-compose.yml ps
```

### Start Services

```bash
# Infrastructure, then the application services when PostgreSQL is ready, then the database backup
sh /opt/gecko/config/start-gecko.sh
```

When `postgres-backup` cannot start, the script says so and starts Gecko all the same.

### Stop Services

```bash
cd /opt/gecko

# Stop application services first
docker compose -f docker-gecko-compose.yml down

# Then stop infrastructure
docker compose -f docker-infra-compose.yml down
```

This usually takes seconds. When services do not react, it can take up to 3 minutes for the applications and another
3 minutes for the infrastructure. Do not shorten it with `-t`: the services save the final state of their tasks while they stop.

### Restart Services

```bash
cd /opt/gecko

# Restart specific service
docker compose -f docker-gecko-compose.yml restart coreapi

# Restart all application services
docker compose -f docker-gecko-compose.yml restart
```

### View Logs

```bash
cd /opt/gecko

# Follow all application logs
docker compose -f docker-gecko-compose.yml logs -f

# Follow specific service
docker compose -f docker-gecko-compose.yml logs -f coreapi

# Infrastructure logs
docker compose -f docker-infra-compose.yml logs -f mongodb
```

### Update Services

```bash
cd /opt/gecko

# Pull latest images
docker compose -f docker-gecko-compose.yml pull

# Restart with new images
docker compose -f docker-gecko-compose.yml up -d
```

### Moving an Install from MongoDB to PostgreSQL

The backend images with the `-pg` tag keep their data in PostgreSQL. They do not read MongoDB, so on an
existing install the data has to be copied while the services are stopped. `mongo-to-postgres.sh` does this.
Do not only copy the new `docker-gecko-compose.yml` and start it: Gecko would come up with an empty database.

Needed first:

- **The last MongoDB version of every service.** Update with the old compose files, let all services start,
  and check in the panel that everything works. A service that is behind stops the transfer.
- **The transfer tool** that belongs to the release, in `mongo-to-postgres/` next to the script. Its
  `appsettings.json` must list the last MongoDB version of every service in `RequiredSourceVersions`.
- **Free disk space** for a compressed MongoDB dump in `/opt/gecko` and for the PostgreSQL data.
- **The same `SHARED_PASSWORD`** before and after. Stored secrets are read with it.
- **A `SERVICE_PASSWORD` of letters, digits and `- _ . ~ !` only.** With any other character `prepare` and `check` stop
  before they change anything: see [Changing SERVICE_PASSWORD](#changing-service_password).
- **Your own changes** to the compose files and `config/otel-collector-config.yml` made in the copy of this repository
  too: other ports, limits, volumes. The script uses the files of the copy, shows what differs from the installed ones and
  asks before it continues. Changed published ports are listed again, and with `-y` the script stops at them.
  The image tags need no change: an install on `staging` or `latest` gets `staging-pg` or `latest-pg`.

Put a copy of this repository in another directory than `/opt/gecko` and run there, as root:

```bash
ansible-vault decrypt /opt/gecko/.env   # only if .env is encrypted

# Adds PostgreSQL and starts it. Gecko keeps running; only the telemetry collector restarts.
# HDD variants: --infra-file docker-infra-hdd-compose.yml or docker-infra-compose-mounted.yml
sh mongo-to-postgres.sh prepare

# Looks for everything that would stop the transfer. Gecko keeps running; repeat until it finds nothing.
sh mongo-to-postgres.sh check

# Checks once more, pulls the new images, stops Gecko, dumps MongoDB, copies the data and starts the -pg images.
sh mongo-to-postgres.sh switch
```

`switch` adds `DATA_ENCRYPTION_KEY` to `.env` when it is missing. Store a copy of it apart from the
database backup, then encrypt `.env` again. Everybody has to sign in again once. Syslog that arrives over
UDP while Gecko is stopped is lost.

Between `prepare` and `switch`, do not run `docker compose -f docker-infra-compose.yml up -d` without a service name. It
recreates the containers whose settings are different in the new file, and it starts `postgres-backup`, which then backs up
a database that is still empty.

With `--enable-systemd`: a start script from an earlier version does not wait for PostgreSQL, and it does not start Gecko when
`postgres-backup` cannot start. It also gives a stop only 90 s, which can be too short. After `switch`, use
`ExecStart=/bin/sh /opt/gecko/config/start-gecko.sh`, `TimeoutStartSec=900` and `TimeoutStopSec=450` in
`/etc/systemd/system/gecko.service`, then run `systemctl daemon-reload`. On Alpine Linux, call the same script in `start()` of
`/etc/init.d/gecko`.

If the transfer finds a problem, Gecko stays stopped and the script says what to do. The reports, the MongoDB
dump (it holds secrets) and the old compose files are in `/opt/gecko/before-postgres`.

**When `switch` stops after the copy.** The message "The data is in PostgreSQL, but not every service started" means that
the copy is complete and only the start failed. The old containers are removed, so a reboot cannot bring the MongoDB version
back. Look at the logs of the service that is not healthy and correct the cause, then either

- run `switch` again: it does not copy again, it only starts the services and the backup, or
- run `rollback`.

"The daily database backup is NOT running" means that Gecko runs, but `postgres-backup` could not start, usually because of
`BACKUP_DIR`. Correct it and run the command from the message; until then there is no backup.

If the host went down during the copy, the MongoDB version starts again after the reboot. Run `switch --recreate-database`.

**Going back:** `sh mongo-to-postgres.sh rollback` starts the old images on MongoDB, which the transfer does not
change. What was saved in Gecko after the switch stays behind in PostgreSQL. To try again later, use
`switch --recreate-database`: it saves the PostgreSQL database to `before-postgres`, then empties it.

`rollback` removes `postgres-backup`: it would go on saving the old copy in PostgreSQL. **After a rollback there is no daily
backup**, because it never included MongoDB. Back MongoDB up yourself, as before the move. The next `switch` starts
`postgres-backup` again, and so does `docker compose -f docker-infra-compose.yml up -d` without a service name.

Keep MongoDB and `before-postgres` until you are sure that you will not go back.

The updater recreates a container with the environment it already has, so an update from the panel does not add
`DATA_ENCRYPTION_KEY`. Without it the services still start: they encrypt with `SHARED_PASSWORD` and log a warning.

### Replacing the Data Encryption Key

```bash
cd /opt/gecko
ansible-vault decrypt .env   # only if .env is encrypted

# 1. In .env, move the current key to DATA_ENCRYPTION_KEY_PREVIOUS and put a new one in
#    DATA_ENCRYPTION_KEY. This prints a new key:
head -c 32 /dev/urandom | base64

# 2. Recreate all backend services together
docker compose -f docker-gecko-compose.yml up -d
```

Then store a copy of the new key apart from the database backup and encrypt `.env` again. New secrets
are encrypted with the new key; older ones stay readable through the previous key until they are saved
again. There is no command that re-encrypts them all, so keep the previous key. Do not replace the key a
second time while secrets of the previous one remain: only one previous key is read.

### PostgreSQL Settings

| Setting | Value | Why |
|---|---|---|
| `max_connections` | 300 | 18 containers with at most 10 connections each in their pool, and up to about 270 in all while they reconnect after a PostgreSQL restart. 290 connections needed about 560 MB of the 1G limit. Each added instance needs up to 15 more |
| `shared_buffers` | 128 MB (PostgreSQL's default) | The configuration data is small; larger values made no measurable difference |
| Memory limit | 2G, HDD variants 1G | |
| Storage | Docker volume `postgres-data`; `/mnt/hdd/postgres-data` with `docker-infra-compose-mounted.yml` | PostgreSQL works on an HDD, but it waits for the disk at every write. Put it on an SSD when there is one |

PostgreSQL takes its password from `SERVICE_PASSWORD` only on its first start: see below for changing it.

### Changing SERVICE_PASSWORD

MongoDB and PostgreSQL keep the password of their first start, so it has to be changed in them as well as in `.env`. Use at
least 12 characters: letters, digits and `- _ . ~ !` only.

```bash
cd /opt/gecko
ansible-vault decrypt .env   # only if .env is encrypted
docker compose -f docker-gecko-compose.yml stop

# 1. Asks for the current password, then for the new one
docker exec -it mongodb mongosh -u default --authenticationDatabase admin admin --eval 'db.changeUserPassword("default", passwordPrompt())'
# Only if this install has PostgreSQL
docker exec -it postgresql psql -U gecko -d gecko -c '\password gecko'

# 2. Put the new password in SERVICE_PASSWORD in .env, then recreate the containers with it
docker compose -f docker-infra-compose.yml up -d
docker compose -f docker-gecko-compose.yml up -d
```

Then set the secret key of the `internal-s3-adapter` storage adapter to the new password, because MinIO uses it too.

### Database Backup and Restore

The `postgres-backup` container backs up the PostgreSQL database every day and reads each backup back to check
it. When the host was off at that time, it catches up. Settings in `.env`, applied with
`docker compose -f docker-infra-compose.yml up -d postgres-backup`:

| Variable | Default | |
|---|---|---|
| `BACKUP_DIR` | `/var/backups/gecko-postgres` | Directory on the host |
| `BACKUP_TIME` | `02:30` | UTC |
| `BACKUP_KEEP_DAYS` | `14` | Older backups are deleted after a new one succeeded. The newest 14 always stay, however old they are |

```bash
docker exec postgres-backup sh /backup.sh now    # back up at once, for example before an update
docker exec postgres-backup sh /backup.sh list
```

**Copy to another machine.** The backups are on the same host as the database, so copy `BACKUP_DIR` elsewhere
regularly. They contain personal data and password hashes: protect them like the database. Keep
`DATA_ENCRYPTION_KEY`, `DATA_ENCRYPTION_KEY_PREVIOUS` (if set) and `SHARED_PASSWORD` too, but in another place. Without
them the stored secrets in a backup cannot be read. ClickHouse and MinIO are not in this backup.

**When a backup fails** it is tried again every 15 minutes, and

- `docker logs postgres-backup` has a line with `ERROR` and the reason;
- the same error goes to Gecko's own logs, as service `gecko.postgres-backup` with level `Error`. The alert rule
  `gecko-postgres-backup-failed` finds it, but nobody gets a message until you add the rule to a policy with a channel
  and recipients. It does not notice a `postgres-backup` container that is stopped;
- after 26 hours without a good backup the container is `unhealthy`, and the rule finds this too, at most once an hour.
  Watch this from outside Gecko as well, because Gecko cannot send alerts while its own database is down:

```bash
docker inspect -f '{{.State.Health.Status}}' postgres-backup   # healthy
```

**Restore.** The services must be stopped; the script refuses while something uses the database. It restores next
to the current database and swaps the two at the end, so a restore that fails changes nothing.

```bash
cd /opt/gecko
ansible-vault decrypt .env   # only if .env is encrypted; docker compose cannot read it otherwise
docker compose -f docker-gecko-compose.yml stop
docker exec postgres-backup sh /backup.sh restore gecko-20260101T023000Z.dump
docker compose -f docker-gecko-compose.yml up -d
ansible-vault encrypt .env   # only if it was encrypted

# The replaced database is kept. Delete it when everything works; the next restore needs that.
docker exec postgres-backup dropdb gecko_before_restore
```

**Restore on an empty server.** You need the backup file, the old `SERVICE_PASSWORD`, `SHARED_PASSWORD` and
`DATA_ENCRYPTION_KEY`, and the same or a newer Gecko version than the one the backup is from.

1. Install Gecko with the old values. The installer asks for the two passwords but **not for the key**: without it, it
   generates a new one. As root:

   ```bash
   read -r DATA_ENCRYPTION_KEY   # paste the old key
   export DATA_ENCRYPTION_KEY
   curl -sSL https://raw.githubusercontent.com/dolusoft/gecko-setup/refs/heads/main/gecko-setup.sh | sh
   ```

2. If the old `.env` had a `DATA_ENCRYPTION_KEY_PREVIOUS`, put it in the new one (decrypt it first).
3. Copy the backup file into `BACKUP_DIR`. Its owner and mode do not matter.
4. Restore it as above. The tables that the new install has already created are replaced. Give the name of the file you
   copied: `list` also shows the new server's own backups, and the first of them is an empty database.

Users, settings and data sources are then those of the old server. The logs in ClickHouse and the files in MinIO are not
in the backup.

If `coreapi` keeps restarting after the restore, look at `docker logs coreapi`. "The stored value cannot be decrypted: it
was saved with the data encryption key ..." means a wrong `DATA_ENCRYPTION_KEY`; "Failed to load certificate" with "pad
block corrupted" means a wrong `SHARED_PASSWORD`. Correct it in `.env` and run
`docker compose -f docker-gecko-compose.yml up -d`; the restore does not have to be repeated.

### Changing the PostgreSQL Image

The image is pinned because its ICU library defines the order of the case-insensitive indexes.
After moving to an image with another ICU version, stop the backend services and run:

```bash
docker exec postgresql psql -U gecko -d gecko -c 'REINDEX DATABASE gecko'
docker exec postgresql psql -U gecko -d gecko -c 'ALTER COLLATION public.case_insensitive REFRESH VERSION'
```

Change the image of `postgres-backup` together with it. A new major version (18) also needs a dump and restore.

### Upgrading an Install Made Before MinIO Used SERVICE_PASSWORD

MinIO's root password is `SERVICE_PASSWORD`. Older compose files used a separate
`MINIO_ROOT_PASSWORD` (the shared default `test2023!!`, or a random value the setup
script wrote to `.env`). CoreApi saves MinIO's password into its `internal-s3-adapter`
storage adapter only on the first install, so taking the new compose files changes
MinIO's password but not the saved one. Until they match, everything that reads or
writes MinIO through that adapter (exports, hotspot assets) fails to authenticate.

After restarting `minio`, `minio-init` and `coreapi` with the new compose files, edit
the `internal-s3-adapter` storage adapter and set its secret key to the value of
`SERVICE_PASSWORD` in `.env`. The `MINIO_ROOT_PASSWORD` line in `.env`, if there is
one, is no longer read and can be removed.

### Upgrading an Install That Published Gateway Port 5101

Older compose files published `gatewayapi` on host port `5101`, and export download links
(emails, panel) pointed at `https://<host>:5101/...`. The gateway is now internal; links go
to `https://<host>/api/v0/content/share/<token>` through the frontend on 443. The backend
images that build links without the port clear the stored `ExportDownloadPort: 5101` by
themselves at CoreApi start (a different port set on purpose is kept). Do the steps in order:

```bash
cd /opt/gecko

# 1. Backend images that build links without the port (the current rc)
docker compose -f docker-gecko-compose.yml pull
docker compose -f docker-gecko-compose.yml up -d coreapi

# 2. Wait until coreapi is healthy, then restart fileexporter: it reads its config only at startup
docker compose -f docker-gecko-compose.yml ps coreapi
docker compose -f docker-gecko-compose.yml restart fileexporter

# 3. Recreate gatewayapi without the host port (and start the rest on the new images)
docker compose -f docker-gecko-compose.yml up -d

# 4. Close the port in the firewall
ufw delete allow 5101/tcp
```

Links sent before the upgrade still carry `:5101` and stop working; they expire after
`DownloadLinkExpirationHours` (24 hours by default) anyway.

---

## Error Handling

| Error | Detection | Resolution |
|-------|-----------|------------|
| Docker install fails | Non-zero exit | Explain importance, abort installation (critical) |
| Ansible install fails | Non-zero exit | Explain encryption purpose, warn about unencrypted .env, offer to continue |
| Vault password skipped | User cancels prompt | Warn about security risk, leave .env unencrypted, complete install |
| Port in use | `ss -tulpn` check | List conflicting process, exit |
| Docker pull fails | Non-zero exit | Retry 3x, then fail with instructions |
| Health check timeout | 5 min deadline | Show logs, suggest troubleshooting |
| Ansible encryption fails | Vault command error | Warn user, continue with unencrypted .env file |

**Graceful Degradation:**
- Script explains each dependency's purpose before installation
- Non-critical failures (Ansible) allow continuation with warnings
- Critical failures (Docker) provide clear error messages and exit
- Users are always informed about security implications of failures
- No resource enforcement - administrators are responsible for ensuring adequate resources

---

## Uninstall

```bash
# Works from any directory
curl -sSL https://raw.githubusercontent.com/dolusoft/gecko-setup/refs/heads/main/gecko-setup.sh | sudo sh -s -- --uninstall

# Or if downloaded:
sudo ./gecko-setup.sh --uninstall

# With verbose output to see what's happening:
curl -sSL https://raw.githubusercontent.com/dolusoft/gecko-setup/refs/heads/main/gecko-setup.sh | sudo sh -s -- --uninstall --verbose
```

**Uninstall Process:**
1. Changes to /opt/gecko directory
2. Checks if .env is encrypted:
   - If encrypted: Prompts for vault password to decrypt
   - If decryption fails: Cannot proceed (Docker Compose needs .env to stop containers)
   - If not encrypted: Proceeds directly
3. Stops all application containers (docker-gecko-compose.yml)
4. Stops all infrastructure containers (docker-infra-compose.yml)
5. Prompt: Remove Docker volumes? (data loss warning)
6. Prompt: Remove /opt/gecko directory?
7. Removes kernel tuning configuration

**Notes:**
- The uninstall works from any directory - it automatically changes to the installation directory before stopping services
- If .env is encrypted, you MUST enter the correct vault password to decrypt it
- Without decrypting .env, containers cannot be stopped properly (environment variables won't match)
- The PostgreSQL backups in `BACKUP_DIR` (`/var/backups/gecko-postgres`) are not removed
- A later install stops when it finds a kept MongoDB volume (`gecko_objectdata`) whose data is not in PostgreSQL: there is no
  PostgreSQL volume, or the install was never switched, or it was rolled back. It would start empty or with old data. To keep
  the data, install the earlier version again and [move it](#moving-an-install-from-mongodb-to-postgresql); to start
  empty, delete the volumes that the message names

---

## Working with Encrypted Configuration

The .env file is encrypted with ansible-vault after installation. You need your vault password to view or edit it.

```bash
cd /opt/gecko

# View encrypted file (prompts for vault password)
ansible-vault view .env

# Edit encrypted file (prompts for vault password)
ansible-vault edit .env

# Manually decrypt/encrypt
ansible-vault decrypt .env  # Prompts for password
# ... make changes to decrypted .env ...
ansible-vault encrypt .env  # Prompts for password

# Change vault password
ansible-vault rekey .env  # Prompts for old and new passwords
```

**Important:**
- Keep your vault password secure and memorable - it's never stored on disk
- Docker Compose reads `.env` automatically when in /opt/gecko directory
- If `.env` is encrypted, you must decrypt it before starting services:
  ```bash
  cd /opt/gecko
  ansible-vault decrypt .env  # Enter vault password
  docker compose -f docker-infra-compose.yml up -d
  # Optionally re-encrypt after starting:
  ansible-vault encrypt .env  # Enter vault password
  ```
- **Security best practice:** Keep .env encrypted when services are not running

---

## Troubleshooting

### Can't see .env file

The .env file is hidden (starts with a dot). Use `ls -la /opt/gecko/` to view it.

### Password validation failing

Ensure your password meets all requirements:
- Minimum 12 characters
- At least one uppercase letter (A-Z)
- At least one lowercase letter (a-z)
- At least one number (0-9)
- At least one special character; in `SERVICE_PASSWORD` only `- _ . ~ !` are allowed

### Services not starting

Check service status:
```bash
cd /opt/gecko

# Check Docker containers
docker ps

# View service status
docker compose -f docker-infra-compose.yml ps
docker compose -f docker-gecko-compose.yml ps
```

View logs:
```bash
# Infrastructure logs
docker compose -f /opt/gecko/docker-infra-compose.yml logs -f

# Application logs
docker compose -f /opt/gecko/docker-gecko-compose.yml logs -f

# Installation log
cat /opt/gecko/logs/install-*.log
```

### Port conflicts

If ports are already in use, stop conflicting services:
```bash
# Check what's using a port
ss -tulpn | grep :443
netstat -tulpn | grep :443

# Stop the conflicting service
systemctl stop <service-name>
```

### Docker permission denied

If you see "permission denied" errors with Docker:
```bash
# Add your user to docker group (already done by installer)
sudo usermod -aG docker $USER

# Logout and login again for changes to take effect
exit
```

### Repository update failures

If you see errors updating package repositories:
```
WARNING: updating http://alpine.adiscon.com/3.7/stable: temporary error (try again later)
[WARN] Repository update failed (attempt 1/3)
```

The script automatically retries 3 times with 5-second delays. If all retries fail:

1. **Check internet connection:**
   ```bash
   ping -c 3 google.com
   ```

2. **Check DNS resolution:**
   ```bash
   nslookup alpine.adiscon.com
   ```

3. **Try different mirror (Alpine):**
   ```bash
   # Edit /etc/apk/repositories and change mirror
   vi /etc/apk/repositories
   ```

4. **Clear package cache:**
   ```bash
   # Alpine
   rm -rf /var/cache/apk/*

   # Ubuntu/Debian
   apt-get clean

   # RHEL/Rocky
   yum clean all
   ```

### Installation failed mid-way

To retry installation:
```bash
# Clean up partial installation
curl -sSL https://raw.githubusercontent.com/dolusoft/gecko-setup/refs/heads/main/gecko-setup.sh | sudo sh -s -- --uninstall

# Run installation again
curl -sSL https://raw.githubusercontent.com/dolusoft/gecko-setup/refs/heads/main/gecko-setup.sh | sudo sh
```

### MongoDB authentication error

If you see MongoDB authentication errors like:
```
MongoDB.Driver.MongoConfigurationException: The connection string 'mongodb://<hidden>@mongodb:27017/?authSource=admin' is not valid.
```

This usually means Docker Compose isn't reading the `.env` file properly.

**First, run the installation with verbose mode to see detailed diagnostics:**
```bash
curl -sSL https://raw.githubusercontent.com/dolusoft/gecko-setup/refs/heads/main/gecko-setup.sh | sudo sh -s -- --verbose
```

If already installed, manually verify the following:

```bash
cd /opt/gecko

# 1. Check .env file exists
ls -la .env

# 2. Verify .env contains SERVICE_PASSWORD
grep SERVICE_PASSWORD .env

# 3. Check if .env is encrypted (should show plain text during first install)
head -1 .env

# 4. Test Docker Compose can read environment variables
docker compose -f docker-infra-compose.yml config | grep MONGO_INITDB_ROOT_PASSWORD

# 5. If the password is showing as empty or missing, manually check:
cat .env
```

If the `.env` file is encrypted (shows `$ANSIBLE_VAULT`), decrypt it:
```bash
cd /opt/gecko
ansible-vault decrypt .env  # Enter your vault password when prompted
```

Make sure you're running Docker Compose from `/opt/gecko` directory where the `.env` file is located.

### Need help

Check the installation log:
```bash
tail -100 /opt/gecko/logs/install-*.log
```

For support, include:
- Operating system and version
- Error messages from logs
- Output of `docker --version` and `docker compose version`