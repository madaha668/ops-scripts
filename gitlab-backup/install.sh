#!/bin/bash

#===============================================================================
# GitLab Backup Solution Installation Script
# Sets up automated backup system with all components
#===============================================================================

set -euo pipefail

# Configuration
BACKUP_DIR="/opt/gitlab-backup"
BACKUP_STORAGE="/backup/gitlab"
SYSTEMD_DIR="/etc/systemd/system"

# Colors
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly RED='\033[0;31m'
readonly NC='\033[0m'

echo -e "${GREEN}GitLab Backup Solution Installer v2.0${NC}"
echo "========================================"
echo ""

# Check if running with appropriate privileges
if [[ $EUID -eq 0 ]]; then
   echo -e "${YELLOW}Warning: Running as root. This script can be run as a normal user with sudo access.${NC}"
fi

# Check for required commands
echo -e "${GREEN}[1/10]${NC} Checking dependencies..."
missing_deps=()
for cmd in docker jq tar gzip sha256sum sendmail; do
    if ! command -v ${cmd} &>/dev/null; then
        missing_deps+=("${cmd}")
    fi
done

if [[ ${#missing_deps[@]} -gt 0 ]]; then
    echo -e "${RED}✗${NC} Missing required dependencies: ${missing_deps[*]}"
    echo ""
    echo "Please install missing dependencies:"
    echo "  sudo apt-get update"
    echo "  sudo apt-get install -y jq coreutils tar gzip sendmail"
    exit 1
fi
echo -e "${GREEN}✓${NC} All dependencies found"

# Check docker group membership
echo -e "${GREEN}[2/10]${NC} Checking Docker access..."
if ! groups | grep -q docker; then
    echo -e "${YELLOW}!${NC} Current user ($(whoami)) is not in docker group"
    echo "  Add user to docker group: sudo usermod -aG docker $(whoami)"
    echo "  Then log out and log back in for changes to take effect"
    exit 1
fi

if ! docker ps &>/dev/null; then
    echo -e "${RED}✗${NC} Cannot access Docker daemon"
    exit 1
fi
echo -e "${GREEN}✓${NC} Docker access verified"

# Step 3: Create directory structure
echo -e "${GREEN}[3/10]${NC} Creating directory structure..."
sudo mkdir -p "${BACKUP_DIR}"
sudo mkdir -p "${BACKUP_DIR}/lib"
sudo mkdir -p "${BACKUP_STORAGE}"/{logs,temp}

# Set ownership to current user
sudo chown -R $(whoami):$(id -gn) "${BACKUP_DIR}"
sudo chown -R $(whoami):$(id -gn) "${BACKUP_STORAGE}"

chmod 750 "${BACKUP_DIR}"
chmod 750 "${BACKUP_STORAGE}"
echo -e "${GREEN}✓${NC} Directories created"

# Step 4: Install common library
echo -e "${GREEN}[4/10]${NC} Installing common library..."
if [[ -f "lib/common.sh" ]]; then
    cp lib/common.sh "${BACKUP_DIR}/lib/"
    chmod 644 "${BACKUP_DIR}/lib/common.sh"
    echo -e "${GREEN}✓${NC} Common library installed"
else
    echo -e "${RED}✗${NC} lib/common.sh not found in current directory"
    exit 1
fi

# Step 5: Install backup scripts
echo -e "${GREEN}[5/10]${NC} Installing backup scripts..."
for script in gitlab-backup.sh gitlab-recovery.sh notify-failure.sh backup-monitor.sh verify-backup.sh; do
    if [[ -f "${script}" ]]; then
        cp "${script}" "${BACKUP_DIR}/"
        chmod +x "${BACKUP_DIR}/${script}"
        echo "  ✓ ${script}"
    else
        echo -e "${YELLOW}  ! ${script} not found, skipping${NC}"
    fi
done
echo -e "${GREEN}✓${NC} Scripts installed"

# Step 6: Install configuration
echo -e "${GREEN}[6/10]${NC} Installing configuration..."
if [[ -f "backup.env" ]]; then
    if [[ -f "${BACKUP_DIR}/backup.env" ]]; then
        echo -e "${YELLOW}!${NC} Existing backup.env found, creating backup"
        cp "${BACKUP_DIR}/backup.env" "${BACKUP_DIR}/backup.env.backup.$(date +%Y%m%d%H%M%S)"
    fi
    cp backup.env "${BACKUP_DIR}/"
    chmod 640 "${BACKUP_DIR}/backup.env"
    echo -e "${GREEN}✓${NC} Configuration installed"
else
    echo -e "${RED}✗${NC} backup.env not found"
    exit 1
fi

# Step 7: Configure environment
echo -e "${GREEN}[7/10]${NC} Configuring environment..."

# Update paths in backup.env if needed
sed -i "s|^GITLAB_BACKUP_DIR=.*|GITLAB_BACKUP_DIR=${BACKUP_DIR}|" "${BACKUP_DIR}/backup.env"
sed -i "s|^BACKUP_STORAGE_ROOT=.*|BACKUP_STORAGE_ROOT=${BACKUP_STORAGE}|" "${BACKUP_DIR}/backup.env"

# Check if GitLab is running and update container name if needed
GITLAB_CONTAINER=$(docker ps --filter "ancestor=gitlab/gitlab-ce" --format "{{.Names}}" | head -n1 || echo "gitlab")
if [[ -n "${GITLAB_CONTAINER}" ]]; then
    sed -i "s|^GITLAB_CONTAINER_NAME=.*|GITLAB_CONTAINER_NAME=${GITLAB_CONTAINER}|" "${BACKUP_DIR}/backup.env"
    echo "  ✓ GitLab container detected: ${GITLAB_CONTAINER}"
fi

# Prompt for email configuration
echo ""
echo -e "${YELLOW}Email Notification Configuration:${NC}"
read -p "Enable email notifications? (y/n): " enable_email
if [[ "${enable_email}" == "y" ]]; then
    read -p "Email FROM address [gitlab-backup@$(hostname)]: " mail_from
    mail_from=${mail_from:-gitlab-backup@$(hostname)}

    read -p "Email TO address (comma-separated): " mail_to

    read -p "SMTP host [localhost]: " smtp_host
    smtp_host=${smtp_host:-localhost}

    read -p "SMTP port [25]: " smtp_port
    smtp_port=${smtp_port:-25}

    sed -i "s|^MAIL_ENABLED=.*|MAIL_ENABLED=true|" "${BACKUP_DIR}/backup.env"
    sed -i "s|^MAIL_FROM=.*|MAIL_FROM=${mail_from}|" "${BACKUP_DIR}/backup.env"
    sed -i "s|^MAIL_TO=.*|MAIL_TO=${mail_to}|" "${BACKUP_DIR}/backup.env"
    sed -i "s|^SMTP_HOST=.*|SMTP_HOST=${smtp_host}|" "${BACKUP_DIR}/backup.env"
    sed -i "s|^SMTP_PORT=.*|SMTP_PORT=${smtp_port}|" "${BACKUP_DIR}/backup.env"

    echo -e "${GREEN}✓${NC} Email notifications configured"
else
    sed -i "s|^MAIL_ENABLED=.*|MAIL_ENABLED=false|" "${BACKUP_DIR}/backup.env"
    echo "  Email notifications disabled"
fi

echo -e "${GREEN}✓${NC} Environment configured"

# Step 8: Install systemd services (requires sudo)
echo -e "${GREEN}[8/10]${NC} Installing systemd services..."

# Create systemd service file
cat > /tmp/gitlab-backup.service <<EOF
[Unit]
Description=GitLab Backup Service
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
User=$(whoami)
Group=$(id -gn)
ExecStart=${BACKUP_DIR}/gitlab-backup.sh
StandardOutput=journal
StandardError=journal
SyslogIdentifier=gitlab-backup

# Security settings
PrivateTmp=yes
NoNewPrivileges=yes

[Install]
WantedBy=multi-user.target
EOF

# Create systemd timer file
cat > /tmp/gitlab-backup.timer <<EOF
[Unit]
Description=GitLab Backup Timer
Requires=gitlab-backup.service

[Timer]
OnCalendar=daily
OnCalendar=*-*-* 02:30:00
RandomizedDelaySec=30min
Persistent=true

[Install]
WantedBy=timers.target
EOF

# Create failure notification service
cat > /tmp/gitlab-backup-failure@.service <<EOF
[Unit]
Description=GitLab Backup Failure Notification for %i
After=network.target

[Service]
Type=oneshot
User=$(whoami)
Group=$(id -gn)
ExecStart=${BACKUP_DIR}/notify-failure.sh %i
StandardOutput=journal
StandardError=journal
EOF

# Install service files with sudo
sudo cp /tmp/gitlab-backup.service "${SYSTEMD_DIR}/"
sudo cp /tmp/gitlab-backup.timer "${SYSTEMD_DIR}/"
sudo cp /tmp/gitlab-backup-failure@.service "${SYSTEMD_DIR}/"

# Clean up temp files
rm /tmp/gitlab-backup.service /tmp/gitlab-backup.timer /tmp/gitlab-backup-failure@.service

echo -e "${GREEN}✓${NC} Systemd services installed"

# Step 9: Reload systemd and enable services
echo -e "${GREEN}[9/10]${NC} Enabling backup services..."
sudo systemctl daemon-reload
sudo systemctl enable gitlab-backup.timer
sudo systemctl start gitlab-backup.timer
echo -e "${GREEN}✓${NC} Backup timer enabled (daily at 2:30 AM with 30min random delay)"

# Step 10: Create initial backup (optional)
echo ""
echo -e "${GREEN}[10/10]${NC} Setup complete!"
echo ""
read -p "Create an initial backup now? (y/n): " create_backup
if [[ "${create_backup}" == "y" ]]; then
    echo -e "${GREEN}Creating initial backup...${NC}"
    "${BACKUP_DIR}/gitlab-backup.sh"
    echo ""
fi

# Display summary
echo ""
echo -e "${GREEN}========================================${NC}"
echo -e "${GREEN}Installation Complete!${NC}"
echo -e "${GREEN}========================================${NC}"
echo ""
echo "Backup Configuration:"
echo "  ✓ Scripts location: ${BACKUP_DIR}"
echo "  ✓ Backup storage: ${BACKUP_STORAGE}"
echo "  ✓ Configuration: ${BACKUP_DIR}/backup.env"
echo "  ✓ Common library: ${BACKUP_DIR}/lib/common.sh"
echo ""
echo "Backup Schedule:"
echo "  ✓ Daily at 2:30 AM (with 30-minute random delay)"
echo "  ✓ Retention: 30 days (configurable in backup.env)"
echo ""
echo "Available Commands:"
echo "  • Manual backup:    ${BACKUP_DIR}/gitlab-backup.sh"
echo "  • Recovery:         ${BACKUP_DIR}/gitlab-recovery.sh"
echo "  • Verify backup:    ${BACKUP_DIR}/verify-backup.sh"
echo "  • Monitor:          ${BACKUP_DIR}/backup-monitor.sh"
echo "  • List backups:     ls -lh ${BACKUP_STORAGE}"
echo ""
echo "Systemd Commands:"
echo "  • Check timer:      systemctl status gitlab-backup.timer"
echo "  • View logs:        journalctl -u gitlab-backup -f"
echo "  • Manual run:       sudo systemctl start gitlab-backup.service"
echo "  • Disable timer:    sudo systemctl disable gitlab-backup.timer"
echo ""
echo -e "${YELLOW}IMPORTANT:${NC}"
echo "1. Review and customize ${BACKUP_DIR}/backup.env"
echo "2. Test backup: ${BACKUP_DIR}/gitlab-backup.sh"
echo "3. Test recovery: DRY_RUN=true ${BACKUP_DIR}/gitlab-recovery.sh"
echo "4. Configure remote backup if needed"
echo "5. Set up cron for monitoring: ${BACKUP_DIR}/backup-monitor.sh"
echo ""
echo -e "${GREEN}Features in this version:${NC}"
echo "  ✓ No encryption (backups are read-only files)"
echo "  ✓ All paths configurable via backup.env"
echo "  ✓ Email notifications instead of Feishu"
echo "  ✓ Improved logging and error handling"
echo "  ✓ Docker containerized GitLab support"
echo "  ✓ Normal user operation (sudo only when needed)"
echo ""
