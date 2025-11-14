#!/bin/bash

#===============================================================================
# Backup Failure Notification Script
# Sends alerts through email when backup fails
#===============================================================================

set -euo pipefail

# Get script directory and load common library
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source common library
if [[ -f "${SCRIPT_DIR}/lib/common.sh" ]]; then
    # shellcheck disable=SC1091
    source "${SCRIPT_DIR}/lib/common.sh"
else
    echo "ERROR: Common library not found at ${SCRIPT_DIR}/lib/common.sh"
    exit 1
fi

# Initialize common environment
init_common || exit 1

# Script parameters
SERVICE_NAME="${1:-gitlab-backup}"
HOSTNAME=$(hostname)
TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S')

#===============================================================================
# Notification
#===============================================================================

# Get last 100 lines of the service log
LOG_TAIL=$(journalctl -u "${SERVICE_NAME}" -n 100 --no-pager 2>/dev/null || echo "Service logs not available")

# Build detailed error message
ERROR_MESSAGE="GitLab Backup Failure Alert

Service: ${SERVICE_NAME}
Hostname: ${HOSTNAME}
Timestamp: ${TIMESTAMP}
User: $(whoami)

FAILURE DETAILS:
================

The GitLab backup has failed. Immediate investigation is required.

RECENT SERVICE LOG:
===================

${LOG_TAIL}

RECOMMENDED ACTIONS:
====================

1. Check disk space: df -h ${BACKUP_STORAGE_ROOT:-/backup/gitlab}
2. Verify GitLab container is running: docker ps | grep gitlab
3. Check backup logs: ls -lh ${BACKUP_STORAGE_ROOT:-/backup/gitlab}/logs/
4. Review latest log file for specific errors
5. Verify configuration: cat ${SCRIPT_DIR}/backup.env
6. Test manual backup: ${SCRIPT_DIR}/gitlab-backup.sh

SYSTEM STATUS:
==============

Docker Status:
$(docker ps --format 'table {{.Names}}\t{{.Status}}' 2>/dev/null || echo "Docker status unavailable")

Disk Usage:
$(df -h ${BACKUP_STORAGE_ROOT:-/backup/gitlab} 2>/dev/null || echo "Disk info unavailable")

Recent Backups:
$(ls -lh ${BACKUP_STORAGE_ROOT:-/backup/gitlab}/20* 2>/dev/null | tail -5 || echo "No recent backups found")

This is an automated notification from the GitLab backup system.
"

# Send email notification
send_failure_notification "GitLab Backup Failed on ${HOSTNAME}" "${ERROR_MESSAGE}"

# Log to syslog
logger -t "${SERVICE_NAME}" -p user.err "Backup failed on ${HOSTNAME} at ${TIMESTAMP}"

# Write to alert file for monitoring systems
ALERT_FILE="/var/log/gitlab-backup-alerts.log"
echo "${TIMESTAMP} - Backup Failed - Service: ${SERVICE_NAME}" >> "${ALERT_FILE}" 2>/dev/null || true

# Also try to write to backup logs if accessible
if [[ -d "${BACKUP_STORAGE_ROOT:-/backup/gitlab}/logs" ]]; then
    echo "${TIMESTAMP} - BACKUP FAILURE NOTIFICATION SENT" >> "${BACKUP_STORAGE_ROOT}/logs/failures.log" 2>/dev/null || true
fi

log_info "Failure notification sent for service: ${SERVICE_NAME}"

exit 0
