#!/bin/bash

#===============================================================================
# GitLab Infrastructure Backup Solution
# Production-ready backup orchestration with verification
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

# Script-specific variables
readonly TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
readonly BACKUP_DIR="${BACKUP_STORAGE_ROOT}/${TIMESTAMP}"
readonly LOG_FILE="${BACKUP_STORAGE_ROOT}/logs/backup_${TIMESTAMP}.log"

#===============================================================================
# Cleanup and Error Handling
#===============================================================================

cleanup() {
    local exit_code=$?

    # Release lock
    release_lock "${LOCK_FILE}"

    # Send notification on failure
    if [[ ${exit_code} -ne 0 ]]; then
        log_error "Backup failed with exit code: ${exit_code}"

        local error_log=$(tail -n 50 "${LOG_FILE}" 2>/dev/null || echo "Log not available")
        send_failure_notification "GitLab Backup Failed on $(hostname)" "${error_log}"
    fi

    exit ${exit_code}
}

trap cleanup EXIT INT TERM

#===============================================================================
# Backup Functions
#===============================================================================

# Initialize backup environment
initialize_backup() {
    log_info "Initializing backup environment"

    # Validate GitLab container
    validate_gitlab_container || {
        log_error "GitLab container validation failed"
        return 1
    }

    # Create backup directory structure
    create_backup_dir "${BACKUP_DIR}/gitlab"
    create_backup_dir "${BACKUP_DIR}/traefik"
    create_backup_dir "${BACKUP_DIR}/runners"
    create_backup_dir "${BACKUP_DIR}/system"

    log_info "Backup directory created: ${BACKUP_DIR}"
}

# Backup GitLab data using native backup
backup_gitlab_native() {
    if [[ "${BACKUP_GITLAB_NATIVE:-true}" != "true" ]]; then
        log_info "GitLab native backup disabled, skipping"
        return 0
    fi

    log_info "Starting GitLab native backup"

    # Trigger GitLab backup
    gitlab_exec gitlab-backup create \
        BACKUP=gitlab_${TIMESTAMP} \
        STRATEGY="${GITLAB_BACKUP_STRATEGY:-copy}" \
        SKIP="${GITLAB_BACKUP_SKIP:-}" \
        2>&1 | tee -a "${LOG_FILE}"

    # Wait for backup to complete
    sleep 5

    # Copy backup file from container
    local backup_file="${GITLAB_INTERNAL_BACKUP_DIR}/gitlab_${TIMESTAMP}_gitlab_backup.tar"
    gitlab_copy_from "${backup_file}" "${BACKUP_DIR}/gitlab/" || {
        log_error "Failed to copy GitLab backup from container"
        return 1
    }

    log_success "GitLab native backup completed"
}

# Backup GitLab volumes
backup_gitlab_volumes() {
    if [[ "${BACKUP_GITLAB_VOLUMES:-true}" != "true" ]]; then
        log_info "GitLab volumes backup disabled, skipping"
        return 0
    fi

    log_info "Backing up GitLab volumes"

    # Convert space-separated volumes to array
    local volumes_array=(${GITLAB_VOLUMES:-gitlab_config gitlab_logs gitlab_data gitlab_backups})

    for volume in "${volumes_array[@]}"; do
        log_info "Backing up volume: ${volume}"

        # Create volume backup using docker run
        docker run --rm \
            -v "${volume}:/source:ro" \
            -v "${BACKUP_DIR}/gitlab:/backup" \
            alpine:latest \
            tar czf "/backup/${volume}_${TIMESTAMP}.tar.gz" -C /source . \
            2>&1 | tee -a "${LOG_FILE}" || {
            log_error "Failed to backup volume: ${volume}"
            return 1
        }
    done

    log_success "GitLab volumes backup completed"
}

# Backup GitLab configuration and secrets
backup_gitlab_secrets() {
    if [[ "${BACKUP_GITLAB_SECRETS:-true}" != "true" ]]; then
        log_info "GitLab secrets backup disabled, skipping"
        return 0
    fi

    log_info "Backing up GitLab secrets and configuration"

    local secrets_dir="${BACKUP_DIR}/gitlab/secrets"
    create_backup_dir "${secrets_dir}"

    # Backup critical configuration files
    gitlab_exec cat /etc/gitlab/gitlab-secrets.json \
        > "${secrets_dir}/gitlab-secrets.json" 2>/dev/null || {
        log_warning "Could not backup gitlab-secrets.json"
    }

    gitlab_exec cat /etc/gitlab/gitlab.rb \
        > "${secrets_dir}/gitlab.rb" 2>/dev/null || {
        log_warning "Could not backup gitlab.rb"
    }

    # Create tarball of secrets (no encryption)
    tar czf "${BACKUP_DIR}/gitlab/secrets_${TIMESTAMP}.tar.gz" \
        -C "${secrets_dir}" . || {
        log_error "Failed to create secrets tarball"
        return 1
    }

    # Remove temporary secrets directory
    rm -rf "${secrets_dir}"

    log_success "GitLab secrets backup completed"
}

# Backup Traefik configuration
backup_traefik() {
    if [[ "${BACKUP_TRAEFIK:-true}" != "true" ]]; then
        log_info "Traefik backup disabled, skipping"
        return 0
    fi

    log_info "Backing up Traefik configuration"

    local traefik_backup_dir="${BACKUP_DIR}/traefik/data"
    create_backup_dir "${traefik_backup_dir}"

    # Backup Traefik files
    if [[ -d "${TRAEFIK_CONFIG_DIR}/certs" ]]; then
        cp -r "${TRAEFIK_CONFIG_DIR}/certs" "${traefik_backup_dir}/" 2>/dev/null || {
            log_warning "Could not backup certificates"
        }
    fi

    if [[ -f "${TRAEFIK_CONFIG_DIR}/traefik-dynamic.yml" ]]; then
        cp "${TRAEFIK_CONFIG_DIR}/traefik-dynamic.yml" "${traefik_backup_dir}/" 2>/dev/null || {
            log_warning "Could not backup traefik-dynamic.yml"
        }
    fi

    if [[ -f "${DOCKER_COMPOSE_FILE}" ]]; then
        cp "${DOCKER_COMPOSE_FILE}" "${traefik_backup_dir}/" 2>/dev/null || {
            log_warning "Could not backup docker-compose.yml"
        }
    fi

    if [[ -f "${TRAEFIK_CONFIG_DIR}/.env" ]]; then
        cp "${TRAEFIK_CONFIG_DIR}/.env" "${traefik_backup_dir}/" 2>/dev/null || {
            log_warning "Could not backup .env file"
        }
    fi

    # Create tarball (no encryption)
    tar czf "${BACKUP_DIR}/traefik_${TIMESTAMP}.tar.gz" \
        -C "${BACKUP_DIR}/traefik" data || {
        log_error "Failed to create Traefik tarball"
        return 1
    }

    # Remove temporary directory
    rm -rf "${BACKUP_DIR}/traefik/data"

    log_success "Traefik backup completed"
}

# Backup GitLab Runners
backup_runners() {
    if [[ "${BACKUP_RUNNERS:-true}" != "true" ]]; then
        log_info "Runners backup disabled, skipping"
        return 0
    fi

    log_info "Backing up GitLab Runners configuration"

    local runners_backup_dir="${BACKUP_DIR}/runners/data"
    create_backup_dir "${runners_backup_dir}"

    # Backup user-level runner configurations
    for user_home in /home/*; do
        if [[ -d "${user_home}/.gitlab-runner" ]]; then
            local username=$(basename "${user_home}")
            log_info "Backing up runner config for user: ${username}"

            create_backup_dir "${runners_backup_dir}/users/${username}"
            cp -r "${user_home}/.gitlab-runner" "${runners_backup_dir}/users/${username}/" 2>/dev/null || {
                log_warning "Could not backup runner config for ${username}"
            }
        fi
    done

    # Backup system-level runner configuration (requires sudo)
    if [[ -d "${RUNNER_SYSTEM_CONFIG_DIR}" ]]; then
        log_info "Backing up system runner configuration"
        create_backup_dir "${runners_backup_dir}/system"
        sudo cp -r "${RUNNER_SYSTEM_CONFIG_DIR}" "${runners_backup_dir}/system/" 2>/dev/null || {
            log_warning "Could not backup system runner configuration"
        }
    fi

    # Backup systemd service files (requires sudo)
    if [[ -f "/etc/systemd/system/gitlab-runner.service" ]]; then
        sudo cp /etc/systemd/system/gitlab-runner.service "${runners_backup_dir}/" 2>/dev/null || {
            log_warning "Could not backup runner service file"
        }
    fi

    # Create tarball (no encryption)
    tar czf "${BACKUP_DIR}/runners_${TIMESTAMP}.tar.gz" \
        -C "${BACKUP_DIR}/runners" data || {
        log_error "Failed to create runners tarball"
        return 1
    }

    # Remove temporary directory
    rm -rf "${BACKUP_DIR}/runners/data"

    log_success "Runners backup completed"
}

# Backup system configuration
backup_system() {
    if [[ "${BACKUP_SYSTEM:-true}" != "true" ]]; then
        log_info "System backup disabled, skipping"
        return 0
    fi

    log_info "Backing up system configuration"

    local system_dir="${BACKUP_DIR}/system"

    # Backup firewall rules (requires sudo)
    sudo ufw status numbered > "${system_dir}/ufw_rules.txt" 2>/dev/null || {
        log_warning "Could not backup UFW rules"
    }

    sudo iptables-save > "${system_dir}/iptables_rules.txt" 2>/dev/null || {
        log_warning "Could not backup iptables rules"
    }

    # Backup Docker configuration (if readable)
    if [[ -f "${DOCKER_CONFIG_DIR}/daemon.json" ]]; then
        sudo cp "${DOCKER_CONFIG_DIR}/daemon.json" "${system_dir}/" 2>/dev/null || {
            log_warning "Could not backup Docker daemon config"
        }
    fi

    # Backup cron jobs
    crontab -l > "${system_dir}/crontab_$(whoami).txt" 2>/dev/null || {
        log_warning "Could not backup user crontab"
    }

    sudo crontab -l > "${system_dir}/crontab_root.txt" 2>/dev/null || {
        log_warning "Could not backup root crontab"
    }

    # Create system info file
    cat > "${system_dir}/system_info.txt" <<EOF
Backup Date: ${TIMESTAMP}
Hostname: $(hostname)
Kernel: $(uname -r)
Docker Version: $(docker --version)
Docker Compose Version: $(docker compose version 2>&1 || echo "Not available")
GitLab Version: $(get_gitlab_version)
GitLab Container: ${GITLAB_CONTAINER_NAME}
Backup Script Version: 2.0
EOF

    log_success "System backup completed"
}

# Create backup manifest
create_manifest() {
    log_info "Creating backup manifest"

    local manifest_file="${BACKUP_DIR}/manifest.json"

    # Start JSON
    cat > "${manifest_file}" <<EOF
{
  "timestamp": "${TIMESTAMP}",
  "hostname": "$(hostname)",
  "backup_version": "2.0",
  "encryption": "none",
  "gitlab_version": "$(get_gitlab_version)",
  "components": {
    "gitlab_native": $([ -f "${BACKUP_DIR}/gitlab/gitlab_${TIMESTAMP}_gitlab_backup.tar" ] && echo "true" || echo "false"),
    "gitlab_volumes": $(ls "${BACKUP_DIR}/gitlab/"*_${TIMESTAMP}.tar.gz 2>/dev/null | wc -l),
    "gitlab_secrets": $([ -f "${BACKUP_DIR}/gitlab/secrets_${TIMESTAMP}.tar.gz" ] && echo "true" || echo "false"),
    "traefik": $([ -f "${BACKUP_DIR}/traefik_${TIMESTAMP}.tar.gz" ] && echo "true" || echo "false"),
    "runners": $([ -f "${BACKUP_DIR}/runners_${TIMESTAMP}.tar.gz" ] && echo "true" || echo "false"),
    "system": $([ -d "${BACKUP_DIR}/system" ] && echo "true" || echo "false")
  },
  "checksums": {
EOF

    # Add checksums for all backup files
    local first=true
    while IFS= read -r file; do
        if [[ -f "${file}" ]]; then
            local checksum=$(sha256sum "${file}" | awk '{print $1}')
            local relative_path="${file#${BACKUP_DIR}/}"

            if [[ "${first}" == "true" ]]; then
                first=false
            else
                echo "," >> "${manifest_file}"
            fi

            echo -n "    \"${relative_path}\": \"${checksum}\"" >> "${manifest_file}"
        fi
    done < <(find "${BACKUP_DIR}" -type f -not -name "manifest.json")

    # Close JSON
    cat >> "${manifest_file}" <<EOF

  }
}
EOF

    log_success "Manifest created"
}

# Sync to remote backup location
sync_remote() {
    if [[ "${REMOTE_BACKUP:-false}" != "true" ]]; then
        log_info "Remote backup not configured, skipping"
        return 0
    fi

    log_info "Syncing backup to remote location"

    if [[ -z "${REMOTE_HOST:-}" ]] || [[ -z "${REMOTE_PATH:-}" ]]; then
        log_error "Remote backup enabled but REMOTE_HOST or REMOTE_PATH not set"
        return 1
    fi

    # Prepare rsync options
    local rsync_opts="-avz --progress"
    if [[ -n "${REMOTE_SSH_KEY:-}" ]]; then
        rsync_opts="${rsync_opts} -e 'ssh -i ${REMOTE_SSH_KEY}'"
    fi

    # Use rsync for efficient transfer
    rsync ${rsync_opts} \
        "${BACKUP_DIR}/" \
        "${REMOTE_USER:+${REMOTE_USER}@}${REMOTE_HOST}:${REMOTE_PATH}/${TIMESTAMP}/" \
        2>&1 | tee -a "${LOG_FILE}" || {
        log_error "Failed to sync to remote location"
        return 1
    }

    log_success "Remote sync completed"
}

#===============================================================================
# Main Backup Orchestration
#===============================================================================

main() {
    log_info "========================================="
    log_info "GitLab Infrastructure Backup Starting"
    log_info "========================================="
    log_info "Timestamp: ${TIMESTAMP}"
    log_info "Hostname: $(hostname)"
    log_info "User: $(whoami)"

    # Acquire lock
    acquire_lock "${LOCK_FILE}" "${LOCK_TIMEOUT:-300}" || {
        log_error "Could not acquire lock"
        exit 1
    }

    # Initialize
    initialize_backup || {
        log_error "Backup initialization failed"
        exit 1
    }

    # Perform backups
    backup_gitlab_native || log_error "GitLab native backup failed"
    backup_gitlab_volumes || log_error "GitLab volumes backup failed"
    backup_gitlab_secrets || log_error "GitLab secrets backup failed"
    backup_traefik || log_error "Traefik backup failed"
    backup_runners || log_error "Runners backup failed"
    backup_system || log_error "System backup failed"

    # Create manifest
    create_manifest

    # Verify backup
    if [[ "${VERIFY_BACKUP:-true}" == "true" ]]; then
        verify_backup_integrity "${BACKUP_DIR}" || {
            send_failure_notification "GitLab Backup Verification Failed" "Backup created but verification failed at ${TIMESTAMP}"
            exit 1
        }
    fi

    # Make backup read-only
    make_backup_readonly "${BACKUP_DIR}"

    # Sync to remote
    sync_remote

    # Cleanup old backups
    cleanup_old_backups
    cleanup_remote_backups

    # Calculate backup size
    local backup_size=$(get_directory_size "${BACKUP_DIR}")

    log_success "========================================="
    log_success "Backup Completed Successfully"
    log_success "========================================="
    log_info "Backup ID: ${TIMESTAMP}"
    log_info "Size: ${backup_size}"
    log_info "Location: ${BACKUP_DIR}"
    log_info "Log: ${LOG_FILE}"

    # Send success notification
    local success_details="Backup ID: ${TIMESTAMP}
Size: ${backup_size}
Location: ${BACKUP_DIR}
Components: GitLab Native, Volumes, Secrets, Traefik, Runners, System
Encryption: None (files are read-only)
Retention: ${RETENTION_DAYS} days"

    send_success_notification "GitLab Backup on $(hostname)" "${success_details}"
}

# Run main function
main "$@"
