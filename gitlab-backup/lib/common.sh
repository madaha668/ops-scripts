#!/bin/bash

#===============================================================================
# GitLab Backup Solution - Common Library
# Shared functions and utilities for all backup scripts
#===============================================================================

# Prevent multiple sourcing
[[ -n "${GITLAB_BACKUP_COMMON_LOADED:-}" ]] && return 0
readonly GITLAB_BACKUP_COMMON_LOADED=1

#===============================================================================
# Color Definitions
#===============================================================================
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m'
readonly NC='\033[0m' # No Color

#===============================================================================
# Configuration Loading
#===============================================================================

# Load configuration from backup.env
load_config() {
    local script_dir="$(cd "$(dirname "${BASH_SOURCE[1]}")" && pwd)"
    local config_file="${script_dir}/backup.env"

    if [[ -f "${config_file}" ]]; then
        # shellcheck disable=SC1090
        source "${config_file}"
    else
        echo -e "${RED}[ERROR]${NC} Configuration file not found: ${config_file}" >&2
        return 1
    fi

    # Set defaults for critical variables
    : "${GITLAB_BACKUP_DIR:=/opt/gitlab-backup}"
    : "${BACKUP_STORAGE_ROOT:=/backup/gitlab}"
    : "${GITLAB_CONTAINER_NAME:=gitlab}"
    : "${LOG_LEVEL:=INFO}"
}

#===============================================================================
# Logging Functions
#===============================================================================

# Get log file path (can be overridden by scripts)
# Use user-writable location by default
get_log_file() {
    echo "${LOG_FILE:-${BACKUP_STORAGE_ROOT}/logs/backup.log}"
}

# Log informational message
log_info() {
    local message="$1"
    local log_file="$(get_log_file)"
    echo -e "${GREEN}[INFO]${NC} $(date '+%Y-%m-%d %H:%M:%S') - ${message}" | tee -a "${log_file}"
}

# Log error message
log_error() {
    local message="$1"
    local log_file="$(get_log_file)"
    echo -e "${RED}[ERROR]${NC} $(date '+%Y-%m-%d %H:%M:%S') - ${message}" | tee -a "${log_file}" >&2
}

# Log warning message
log_warning() {
    local message="$1"
    local log_file="$(get_log_file)"
    echo -e "${YELLOW}[WARN]${NC} $(date '+%Y-%m-%d %H:%M:%S') - ${message}" | tee -a "${log_file}"
}

# Log success message
log_success() {
    local message="$1"
    local log_file="$(get_log_file)"
    echo -e "${GREEN}[PASS]${NC} $(date '+%Y-%m-%d %H:%M:%S') - ${message}" | tee -a "${log_file}"
}

# Log prompt message (no timestamp, interactive)
log_prompt() {
    echo -e "${BLUE}[PROMPT]${NC} $1"
}

#===============================================================================
# Email Notification Functions
#===============================================================================

# Send email notification
# Usage: send_email_alert "subject" "message" [priority]
# Priority: normal (default), high, critical
send_email_alert() {
    local subject="$1"
    local message="$2"
    local priority="${3:-normal}"

    # Check if email is enabled
    if [[ "${MAIL_ENABLED:-false}" != "true" ]]; then
        log_info "Email notifications disabled, skipping alert"
        return 0
    fi

    # Validate required email settings
    if [[ -z "${MAIL_TO:-}" ]]; then
        log_warning "MAIL_TO not configured, cannot send email"
        return 1
    fi

    # Set defaults
    local mail_from="${MAIL_FROM:-gitlab-backup@$(hostname)}"
    local mail_subject_prefix="${MAIL_SUBJECT_PREFIX:-[GitLab Backup]}"
    local smtp_host="${SMTP_HOST:-localhost}"
    local smtp_port="${SMTP_PORT:-25}"

    # Add priority to subject if needed
    local priority_prefix=""
    case "${priority}" in
        high)
            priority_prefix="[HIGH] "
            ;;
        critical)
            priority_prefix="[CRITICAL] "
            ;;
    esac

    local full_subject="${mail_subject_prefix} ${priority_prefix}${subject}"

    # Create email content
    local email_content="From: ${mail_from}
To: ${MAIL_TO}
Subject: ${full_subject}
Date: $(date -R)

${message}

--
GitLab Backup System
Hostname: $(hostname)
Timestamp: $(date '+%Y-%m-%d %H:%M:%S')
"

    # Send email using sendmail or SMTP
    if command -v sendmail &>/dev/null; then
        echo "${email_content}" | sendmail -t
        log_info "Email notification sent: ${full_subject}"
    elif command -v mailx &>/dev/null; then
        echo "${message}" | mailx -s "${full_subject}" -r "${mail_from}" "${MAIL_TO}"
        log_info "Email notification sent via mailx: ${full_subject}"
    else
        log_error "No email client found (sendmail or mailx required)"
        return 1
    fi
}

# Send success notification
send_success_notification() {
    local operation="$1"
    local details="${2:-}"

    local message="Operation: ${operation}
Status: SUCCESS
${details}

This is an automated notification from the GitLab backup system."

    send_email_alert "Success: ${operation}" "${message}" "normal"
}

# Send failure notification
send_failure_notification() {
    local operation="$1"
    local error_details="${2:-}"

    local message="Operation: ${operation}
Status: FAILED

Error Details:
${error_details}

Please investigate immediately.

This is an automated notification from the GitLab backup system."

    send_email_alert "FAILURE: ${operation}" "${message}" "critical"
}

#===============================================================================
# Backup Management Functions
#===============================================================================

# List available backups
list_backups() {
    local backup_root="${BACKUP_STORAGE_ROOT}"

    log_info "Available backups in ${backup_root}:"
    echo ""

    local backup_count=0
    for backup_dir in "${backup_root}"/20*; do
        if [[ -d "${backup_dir}" ]] && [[ -f "${backup_dir}/manifest.json" ]]; then
            local timestamp=$(basename "${backup_dir}")
            local size=$(du -sh "${backup_dir}" | cut -f1)
            local manifest_info=$(jq -r '.components | to_entries[] | select(.value == true or .value > 0) | .key' "${backup_dir}/manifest.json" 2>/dev/null | tr '\n' ', ' | sed 's/,$//')

            echo -e "  ${GREEN}${timestamp}${NC} - Size: ${size} - Components: [${manifest_info}]"
            backup_count=$((backup_count + 1))
        fi
    done

    if [[ ${backup_count} -eq 0 ]]; then
        log_error "No valid backups found in ${backup_root}"
        return 1
    fi

    echo ""
    echo "Total backups: ${backup_count}"
}

# Select backup for operations
# Usage: select_backup [mode]
# Modes: latest (default), specific timestamp, or empty for interactive
select_backup() {
    local mode="${1:-latest}"
    local backup_root="${BACKUP_STORAGE_ROOT}"

    case "${mode}" in
        latest)
            # Return most recent backup
            local latest=$(ls -1d "${backup_root}"/20* 2>/dev/null | sort -r | head -n1)
            if [[ -d "${latest}" ]]; then
                echo "${latest}"
                return 0
            else
                log_error "No backups found"
                return 1
            fi
            ;;
        20[0-9][0-9][0-9][0-9][0-9][0-9]_[0-9][0-9][0-9][0-9][0-9][0-9])
            # Specific timestamp provided
            if [[ -d "${backup_root}/${mode}" ]]; then
                echo "${backup_root}/${mode}"
                return 0
            else
                log_error "Backup not found: ${mode}"
                return 1
            fi
            ;;
        *)
            log_error "Invalid backup selection mode: ${mode}"
            return 1
            ;;
    esac
}

# Verify backup integrity
verify_backup_integrity() {
    local backup_dir="$1"

    log_info "Verifying backup integrity for $(basename "${backup_dir}")"

    # Check manifest exists
    if [[ ! -f "${backup_dir}/manifest.json" ]]; then
        log_error "Backup manifest not found"
        return 1
    fi

    # Verify checksums
    local verification_failed=0
    while IFS= read -r file; do
        local filepath="${backup_dir}/${file}"
        if [[ -f "${filepath}" ]]; then
            local expected_checksum=$(jq -r ".checksums[\"${file}\"]" "${backup_dir}/manifest.json")
            local actual_checksum=$(sha256sum "${filepath}" | awk '{print $1}')

            if [[ "${expected_checksum}" != "${actual_checksum}" ]]; then
                log_error "Checksum mismatch for ${file}"
                verification_failed=1
            fi
        else
            log_error "Missing file: ${file}"
            verification_failed=1
        fi
    done < <(jq -r '.checksums | keys[]' "${backup_dir}/manifest.json")

    if [[ ${verification_failed} -eq 0 ]]; then
        log_success "Backup integrity verified"
        return 0
    else
        log_error "Backup integrity check failed"
        return 1
    fi
}

#===============================================================================
# Docker Utility Functions
#===============================================================================

# Check if GitLab container is running
is_gitlab_running() {
    docker ps --format '{{.Names}}' | grep -q "^${GITLAB_CONTAINER_NAME}$"
}

# Execute command in GitLab container
gitlab_exec() {
    local command="$*"
    docker exec -t "${GITLAB_CONTAINER_NAME}" ${command}
}

# Copy file from GitLab container
gitlab_copy_from() {
    local src="$1"
    local dest="$2"
    docker cp "${GITLAB_CONTAINER_NAME}:${src}" "${dest}"
}

# Copy file to GitLab container
gitlab_copy_to() {
    local src="$1"
    local dest="$2"
    docker cp "${src}" "${GITLAB_CONTAINER_NAME}:${dest}"
}

# Get GitLab container version
get_gitlab_version() {
    if is_gitlab_running; then
        gitlab_exec cat /opt/gitlab/version-manifest.txt 2>/dev/null | grep "gitlab-ce" | awk '{print $2}' || echo "Unknown"
    else
        echo "Container not running"
    fi
}

# Stop GitLab services (within container)
stop_gitlab_services() {
    log_info "Stopping GitLab services"
    gitlab_exec gitlab-ctl stop puma 2>/dev/null || log_warning "Could not stop puma"
    gitlab_exec gitlab-ctl stop sidekiq 2>/dev/null || log_warning "Could not stop sidekiq"
}

# Start GitLab services (within container)
start_gitlab_services() {
    log_info "Starting GitLab services"
    gitlab_exec gitlab-ctl start puma 2>/dev/null || log_warning "Could not start puma"
    gitlab_exec gitlab-ctl start sidekiq 2>/dev/null || log_warning "Could not start sidekiq"
}

#===============================================================================
# Lock File Management
#===============================================================================

# Acquire lock with timeout
# Usage: acquire_lock "lockfile_path" [timeout_seconds]
acquire_lock() {
    local lock_file="$1"
    local timeout="${2:-300}"
    local elapsed=0

    while [[ -f "${lock_file}" ]] && [[ ${elapsed} -lt ${timeout} ]]; do
        log_warning "Waiting for previous operation to complete..."
        sleep 10
        elapsed=$((elapsed + 10))
    done

    if [[ -f "${lock_file}" ]]; then
        log_error "Failed to acquire lock after ${timeout} seconds"
        return 1
    fi

    echo $$ > "${lock_file}"
    return 0
}

# Release lock
release_lock() {
    local lock_file="$1"
    if [[ -f "${lock_file}" ]]; then
        rm -f "${lock_file}"
    fi
}

#===============================================================================
# File System Utilities
#===============================================================================

# Create directory with proper permissions
create_backup_dir() {
    local dir_path="$1"
    local permissions="${2:-750}"

    if [[ ! -d "${dir_path}" ]]; then
        mkdir -p "${dir_path}"
        chmod "${permissions}" "${dir_path}"
        log_info "Created directory: ${dir_path}"
    fi
}

# Make backup files read-only
make_backup_readonly() {
    local backup_dir="$1"

    log_info "Setting backup files to read-only"

    # Make all files read-only (owner can read, group can read, no write for anyone)
    find "${backup_dir}" -type f -exec chmod 440 {} \;

    # Make directories read and execute only
    find "${backup_dir}" -type d -exec chmod 550 {} \;

    log_success "Backup files set to read-only"
}

# Check if running with appropriate privileges
check_privileges() {
    # Check if user is in docker group
    if ! groups | grep -q docker; then
        log_error "User must be in 'docker' group to run this script"
        log_info "Add user to docker group with: sudo usermod -aG docker \${USER}"
        return 1
    fi

    # Test docker access
    if ! docker ps &>/dev/null; then
        log_error "Cannot access Docker daemon. Ensure Docker is running and user has docker group access"
        return 1
    fi

    # Check if sudo is available for privileged operations
    if ! sudo -n true 2>/dev/null; then
        log_warning "Sudo access may be required for some operations (systemd, /etc files)"
        log_info "You may be prompted for sudo password"
    fi

    return 0
}

# Calculate directory size
get_directory_size() {
    local dir_path="$1"
    du -sh "${dir_path}" 2>/dev/null | cut -f1
}

#===============================================================================
# Cleanup Functions
#===============================================================================

# Cleanup old backups based on retention policy
cleanup_old_backups() {
    local retention_days="${RETENTION_DAYS:-30}"
    local backup_root="${BACKUP_STORAGE_ROOT}"

    log_info "Cleaning up backups older than ${retention_days} days"

    local removed_count=0
    while IFS= read -r backup_dir; do
        if [[ -d "${backup_dir}" ]]; then
            log_info "Removing old backup: $(basename "${backup_dir}")"

            # Remove read-only protection before deletion
            chmod -R u+w "${backup_dir}"
            rm -rf "${backup_dir}"
            removed_count=$((removed_count + 1))
        fi
    done < <(find "${backup_root}" -maxdepth 1 -type d -name "20*" -mtime +${retention_days} 2>/dev/null)

    if [[ ${removed_count} -gt 0 ]]; then
        log_info "Removed ${removed_count} old backup(s)"
    else
        log_info "No old backups to remove"
    fi
}

# Remote backup cleanup
cleanup_remote_backups() {
    local retention_days="${RETENTION_DAYS:-30}"

    if [[ "${REMOTE_BACKUP:-false}" != "true" ]]; then
        return 0
    fi

    if [[ -z "${REMOTE_HOST:-}" ]] || [[ -z "${REMOTE_PATH:-}" ]]; then
        log_warning "Remote backup cleanup skipped: REMOTE_HOST or REMOTE_PATH not set"
        return 0
    fi

    log_info "Cleaning up remote backups older than ${retention_days} days"

    ssh "${REMOTE_HOST}" "find ${REMOTE_PATH} -maxdepth 1 -type d -name '20*' -mtime +${retention_days} -exec rm -rf {} \;" 2>/dev/null || {
        log_warning "Could not clean remote old backups"
    }
}

#===============================================================================
# Validation Functions
#===============================================================================

# Validate required commands are available
validate_dependencies() {
    local missing_deps=()

    local required_commands=("docker" "jq" "tar" "gzip" "sha256sum")

    for cmd in "${required_commands[@]}"; do
        if ! command -v "${cmd}" &>/dev/null; then
            missing_deps+=("${cmd}")
        fi
    done

    if [[ ${#missing_deps[@]} -gt 0 ]]; then
        log_error "Missing required dependencies: ${missing_deps[*]}"
        return 1
    fi

    log_success "All dependencies validated"
    return 0
}

# Validate GitLab container exists and is accessible
validate_gitlab_container() {
    if ! docker ps -a --format '{{.Names}}' | grep -q "^${GITLAB_CONTAINER_NAME}$"; then
        log_error "GitLab container '${GITLAB_CONTAINER_NAME}' not found"
        return 1
    fi

    if ! is_gitlab_running; then
        log_warning "GitLab container is not running"
        return 1
    fi

    log_success "GitLab container validated"
    return 0
}

#===============================================================================
# Initialization
#===============================================================================

# Initialize common environment
init_common() {
    # Check privileges first
    check_privileges || return 1

    # Load configuration
    load_config || return 1

    # Validate dependencies
    validate_dependencies || return 1

    # Ensure backup directories exist and are writable
    create_backup_dir "${BACKUP_STORAGE_ROOT}" "750"
    create_backup_dir "${BACKUP_STORAGE_ROOT}/logs" "750"

    return 0
}

# Export functions for use in other scripts
export -f log_info log_error log_warning log_success log_prompt
export -f send_email_alert send_success_notification send_failure_notification
export -f list_backups select_backup verify_backup_integrity
export -f is_gitlab_running gitlab_exec gitlab_copy_from gitlab_copy_to
export -f get_gitlab_version stop_gitlab_services start_gitlab_services
export -f acquire_lock release_lock
export -f create_backup_dir make_backup_readonly get_directory_size check_privileges
export -f cleanup_old_backups cleanup_remote_backups
export -f validate_dependencies validate_gitlab_container
