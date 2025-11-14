# GitLab Infrastructure Backup & Recovery Solution v2.0

## Overview

This comprehensive backup solution provides automated backups for your entire GitLab infrastructure with rapid recovery capabilities. Designed for GitLab CE running in Docker containers on Debian Bookworm 12.12.

**Version 2.0 Improvements:**
- ✅ No encryption overhead (backups protected by read-only file permissions)
- ✅ All paths configurable via `backup.env`
- ✅ Email notifications (replaces Feishu)
- ✅ Shared common library reduces code duplication
- ✅ Normal user operation (sudo only when required)
- ✅ Improved error handling and logging

## Features

### Backup Capabilities
- **Native GitLab backups** using gitlab-backup tool
- **Docker volume backups** for all GitLab data
- **Configuration backups** including secrets and settings
- **Traefik configuration** including certificates
- **GitLab Runner configurations** (user and system level)
- **System configuration** (firewall rules, cron jobs)

### Security Features
- **Read-only backups** with strict file permissions (440/550)
- **Backup integrity verification** using SHA256 checksums
- **Manifest files** for backup validation
- **Configurable paths** - no hard-coded values

### Automation
- **Systemd timers** for scheduled backups
- **Email notifications** via SMTP
- **Automatic retention management** with configurable periods
- **Lock file management** to prevent concurrent backups
- **Health monitoring** with alerting

### Recovery Options
- **Interactive recovery mode** with menu-driven selection
- **Automated recovery mode** for rapid restoration
- **Dry-run capability** for testing recovery procedures
- **Component-selective recovery** for targeted restoration
- **Point-in-time recovery** from any backup

## Prerequisites

### System Requirements
```bash
# Debian Bookworm 12.12 or compatible
# User must be in docker and sudo groups

# Required packages
sudo apt-get update
sudo apt-get install -y jq coreutils tar gzip sendmail bc

# Docker and Docker Compose must be installed
# GitLab CE must be running in a Docker container
```

### User Setup
```bash
# Add user to docker group
sudo usermod -aG docker $USER

# Add user to sudo group (if not already)
sudo usermod -aG sudo $USER

# Log out and log back in for group changes to take effect
```

## Installation

### Quick Installation
```bash
# Clone or download the backup solution
cd /path/to/gitlab-backup

# Run the installer (as normal user)
./install.sh

# The installer will:
# 1. Check dependencies and permissions
# 2. Create directory structure (/opt/gitlab-backup, /backup/gitlab)
# 3. Install common library and scripts
# 4. Configure email notifications
# 5. Install systemd services
# 6. Enable automated backups
```

### Manual Installation
```bash
# Create directories
sudo mkdir -p /opt/gitlab-backup/lib
sudo mkdir -p /backup/gitlab/{logs,temp}
sudo chown -R $USER:$USER /opt/gitlab-backup /backup/gitlab

# Copy scripts
cp lib/common.sh /opt/gitlab-backup/lib/
cp gitlab-backup.sh /opt/gitlab-backup/
cp gitlab-recovery.sh /opt/gitlab-backup/
cp notify-failure.sh /opt/gitlab-backup/
cp backup-monitor.sh /opt/gitlab-backup/
cp verify-backup.sh /opt/gitlab-backup/
chmod +x /opt/gitlab-backup/*.sh

# Copy configuration
cp backup.env /opt/gitlab-backup/
chmod 640 /opt/gitlab-backup/backup.env

# Edit configuration
nano /opt/gitlab-backup/backup.env

# Install systemd services
sudo cp systemd/*.service /etc/systemd/system/
sudo cp systemd/*.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable gitlab-backup.timer
sudo systemctl start gitlab-backup.timer
```

## Configuration

### Environment Variables
Edit `/opt/gitlab-backup/backup.env`:

```bash
# Directory Paths
GITLAB_BACKUP_DIR=/opt/gitlab-backup
BACKUP_STORAGE_ROOT=/backup/gitlab
DOCKER_COMPOSE_FILE=/path/to/your/docker-compose.yml

# Docker Configuration
GITLAB_CONTAINER_NAME=gitlab
GITLAB_URL=https://gitlab.local:50443

# Email Notifications
MAIL_ENABLED=true
MAIL_FROM=gitlab-backup@example.com
MAIL_TO=admin@example.com,ops@example.com
SMTP_HOST=localhost
SMTP_PORT=25

# Backup Settings
RETENTION_DAYS=30
LOG_LEVEL=INFO

# Remote Backup (optional)
REMOTE_BACKUP=false
#REMOTE_HOST=backup-server.example.com
#REMOTE_PATH=/backup/gitlab-remote

# Component Selection
BACKUP_GITLAB_NATIVE=true
BACKUP_GITLAB_VOLUMES=true
BACKUP_GITLAB_SECRETS=true
BACKUP_TRAEFIK=true
BACKUP_RUNNERS=true
BACKUP_SYSTEM=true

# GitLab Backup Options
GITLAB_BACKUP_SKIP=builds,artifacts,pages
```

### Scheduling
Default schedule is daily at 2:30 AM with 30-minute random delay. Modify `/etc/systemd/system/gitlab-backup.timer`:

```ini
[Timer]
OnCalendar=daily
OnCalendar=*-*-* 02:30:00
RandomizedDelaySec=30min
```

Apply changes:
```bash
sudo systemctl daemon-reload
sudo systemctl restart gitlab-backup.timer
```

## Usage

### Manual Backup
```bash
# Run a manual backup
/opt/gitlab-backup/gitlab-backup.sh

# Run with custom retention
RETENTION_DAYS=60 /opt/gitlab-backup/gitlab-backup.sh

# Run with remote sync
REMOTE_BACKUP=true REMOTE_HOST=backup.example.com \
  /opt/gitlab-backup/gitlab-backup.sh
```

### Recovery Operations

#### Interactive Recovery
```bash
# Start interactive recovery wizard
/opt/gitlab-backup/gitlab-recovery.sh

# Test recovery without making changes
DRY_RUN=true /opt/gitlab-backup/gitlab-recovery.sh
```

#### Automated Recovery
```bash
# Recover from latest backup
/opt/gitlab-backup/gitlab-recovery.sh automated

# Recover from specific backup
/opt/gitlab-backup/gitlab-recovery.sh automated 20250115_120000

# Dry run automated recovery
DRY_RUN=true /opt/gitlab-backup/gitlab-recovery.sh automated
```

#### List Available Backups
```bash
/opt/gitlab-backup/gitlab-recovery.sh list
```

### Monitoring

#### Check Backup Status
```bash
# Run monitoring check
/opt/gitlab-backup/backup-monitor.sh

# Generate detailed report
/opt/gitlab-backup/backup-monitor.sh --report

# Check systemd timer status
systemctl status gitlab-backup.timer

# View backup logs
journalctl -u gitlab-backup -f
```

#### Verify Backups
```bash
# Verify latest backup
/opt/gitlab-backup/verify-backup.sh

# Verify specific backup
/opt/gitlab-backup/verify-backup.sh 20250115_120000

# Verify with test restore (resource intensive)
SKIP_TEST_RESTORE=false /opt/gitlab-backup/verify-backup.sh
```

#### Set Up Monitoring Cron
```bash
# Add to crontab for hourly monitoring
crontab -e

# Add this line:
0 * * * * /opt/gitlab-backup/backup-monitor.sh || echo "Backup monitoring alert"
```

## Recovery Procedures

### Complete System Recovery
1. **Prepare the environment**
   ```bash
   # Ensure Docker and Docker Compose are installed
   # Ensure GitLab container is created (can be stopped)
   docker ps -a | grep gitlab
   ```

2. **Run recovery**
   ```bash
   /opt/gitlab-backup/gitlab-recovery.sh
   # Select option 1 for full recovery
   ```

3. **Verify recovery**
   ```bash
   # Check GitLab
   docker exec gitlab gitlab-rake gitlab:check

   # Check web access
   curl -k https://gitlab.local:50443/-/health

   # Verify runners
   sudo gitlab-runner verify
   ```

### Selective Recovery

#### GitLab Data Only
```bash
/opt/gitlab-backup/gitlab-recovery.sh
# Select option 2
```

#### Configuration Only
```bash
/opt/gitlab-backup/gitlab-recovery.sh
# Select option 3
```

#### Traefik Configuration
```bash
/opt/gitlab-backup/gitlab-recovery.sh
# Select option 5
```

## Backup Structure

```
/backup/gitlab/
├── 20250115_020000/
│   ├── gitlab/
│   │   ├── gitlab_20250115_020000_gitlab_backup.tar
│   │   ├── gitlab_config_20250115_020000.tar.gz
│   │   ├── gitlab_data_20250115_020000.tar.gz
│   │   ├── gitlab_logs_20250115_020000.tar.gz
│   │   └── secrets_20250115_020000.tar.gz  # NO ENCRYPTION
│   ├── traefik_20250115_020000.tar.gz
│   ├── runners_20250115_020000.tar.gz
│   ├── system/
│   │   ├── ufw_rules.txt
│   │   ├── iptables_rules.txt
│   │   └── system_info.txt
│   └── manifest.json
└── logs/
    └── backup_20250115_020000.log
```

**Note:** Files are read-only (permissions 440/550) for protection.

## Troubleshooting

### Common Issues

#### Backup Fails with Lock Error
```bash
# Remove stale lock file
sudo rm -f /var/lock/gitlab-backup.lock

# Restart backup
/opt/gitlab-backup/gitlab-backup.sh
```

#### Permission Issues
```bash
# Verify user is in docker group
groups | grep docker

# Verify docker access
docker ps

# Fix ownership if needed
sudo chown -R $USER:$USER /opt/gitlab-backup /backup/gitlab
```

#### Disk Space Issues
```bash
# Check disk usage
df -h /backup

# Clean old backups manually (change permissions first)
sudo chmod -R u+w /backup/gitlab/TIMESTAMP
sudo rm -rf /backup/gitlab/TIMESTAMP
```

#### Recovery Verification Failed
```bash
# Check manifest
cat /backup/gitlab/TIMESTAMP/manifest.json

# Verify checksums manually
cd /backup/gitlab/TIMESTAMP
sha256sum -c <(jq -r '.checksums | to_entries[] | "\(.value)  \(.key)"' manifest.json)
```

#### Email Notifications Not Working
```bash
# Test sendmail
echo "Test" | sendmail -v your@email.com

# Check SMTP configuration
cat /opt/gitlab-backup/backup.env | grep MAIL

# Check logs
journalctl -u gitlab-backup -n 100
```

### Debug Mode
```bash
# Enable debug output
bash -x /opt/gitlab-backup/gitlab-backup.sh
```

## Best Practices

### Security
1. **Protect backups**: Ensure `/backup/gitlab` has proper ownership and permissions
2. **Test recovery regularly**: Run dry-run recovery monthly
3. **Monitor backup age**: Set up alerts for failed or old backups
4. **Secure remote backups**: Use SSH keys for remote sync
5. **Review access**: Only necessary users should have sudo access

### Operational
1. **Verify backups**: Always check backup integrity after creation
2. **Document recovery**: Keep recovery procedures updated
3. **Test restore procedure**: Perform test restores quarterly
4. **Monitor disk space**: Ensure adequate space for backups
5. **Multiple backup locations**: Use both local and remote storage

### Maintenance
1. **Update scripts**: Keep backup scripts current with GitLab updates
2. **Review logs**: Regularly check backup logs for warnings
3. **Adjust retention**: Balance storage costs with recovery needs
4. **Optimize timing**: Schedule backups during low-usage periods
5. **Update documentation**: Keep this guide current with changes

## Performance Tuning

### Optimize Backup Speed
```bash
# Adjust compression level (1-9, default 6)
# Lower = faster but larger files
sed -i 's/BACKUP_COMPRESSION_LEVEL=.*/BACKUP_COMPRESSION_LEVEL=3/' /opt/gitlab-backup/backup.env

# Adjust parallel jobs (default 4)
sed -i 's/BACKUP_PARALLEL_JOBS=.*/BACKUP_PARALLEL_JOBS=8/' /opt/gitlab-backup/backup.env
```

### Reduce System Impact
```bash
# Backups already run with nice level 10 (lower priority)
# Adjust in backup.env if needed:
BACKUP_NICE_LEVEL=15
BACKUP_IO_CLASS=idle
```

## Architecture

### Component Overview

```
┌─────────────────────────────────────────┐
│         lib/common.sh                   │
│  (Shared functions & utilities)         │
└─────────────────────────────────────────┘
              ↑     ↑     ↑     ↑
              │     │     │     │
    ┌─────────┴─┐ ┌─┴──────┐ ┌─┴──────────┐
    │ gitlab-   │ │gitlab- │ │verify-     │
    │ backup.sh │ │recovery│ │backup.sh   │
    │           │ │.sh     │ │            │
    └───────────┘ └────────┘ └────────────┘
         │             │            │
         ├─────────────┼────────────┤
         │             │            │
    ┌────▼─────────────▼────────────▼────┐
    │      backup.env (Configuration)    │
    └────────────────────────────────────┘
```

### Key Design Decisions

1. **No Encryption**: Simplified management; rely on filesystem permissions (440/550)
2. **Common Library**: Reduced code duplication from ~40% to single source
3. **Email Instead of Feishu**: Standard SMTP for universal compatibility
4. **Normal User**: Sudo only when required (systemd, /etc files)
5. **Docker Native**: Designed for containerized GitLab deployments

## Migration from v1.0

If upgrading from version 1.0:

```bash
# Backup old encrypted backups before migration
cp -r /backup/gitlab /backup/gitlab.v1.backup

# Old backups with .enc files cannot be restored with v2.0
# You'll need the old scripts to restore encrypted backups

# After installing v2.0, all new backups will be unencrypted
# Gradually phase out v1.0 backups as retention expires
```

## Support

### Logs Location
- Backup logs: `/backup/gitlab/logs/`
- System logs: `journalctl -u gitlab-backup`
- Recovery logs: `/opt/gitlab-backup/recovery_*.log`

### Health Checks
- Monitor script: `/opt/gitlab-backup/backup-monitor.sh`
- Systemd status: `systemctl status gitlab-backup.timer`
- Last backup: `ls -la /backup/gitlab/ | tail -2`

### Getting Help

1. Check logs for specific error messages
2. Verify all prerequisites are met
3. Test manually: `/opt/gitlab-backup/gitlab-backup.sh`
4. Use dry-run mode: `DRY_RUN=true /opt/gitlab-backup/gitlab-recovery.sh`

## License

This backup solution is provided as-is for use with GitLab CE installations. Ensure compliance with your organization's backup and data retention policies.

---

**Version:** 2.0
**Last Updated:** 2025-11-13
**Tested On:** Debian Bookworm 12.12, GitLab CE (Docker), Docker 24.x
