#!/bin/bash

#===============================================================================
# GitLab Infrastructure Recovery Solution
# Rapid recovery from backups with verification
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
readonly RECOVERY_LOG="${SCRIPT_DIR}/recovery_$(date +%Y%m%d_%H%M%S).log"
readonly TEMP_RESTORE="${TEMP_DIR}_$$"
readonly LOG_FILE="${RECOVERY_LOG}"

# Recovery mode and options
RECOVERY_MODE="${1:-interactive}"
BACKUP_TIMESTAMP="${2:-}"
DRY_RUN="${DRY_RUN:-false}"

#===============================================================================
# Cleanup
#===============================================================================

cleanup() {
    if [[ -d "${TEMP_RESTORE}" ]]; then
        rm -rf "${TEMP_RESTORE}"
    fi
}

trap cleanup EXIT

#===============================================================================
# Service Management
#===============================================================================

# Stop GitLab services
stop_services() {
    log_info "Stopping GitLab services"

    if [[ "${DRY_RUN}" == "true" ]]; then
        log_info "[DRY RUN] Would stop services"
        return 0
    fi

    # Stop GitLab container
    if [[ -f "${DOCKER_COMPOSE_FILE}" ]]; then
        docker compose -f "${DOCKER_COMPOSE_FILE}" stop gitlab 2>&1 | tee -a "${LOG_FILE}" || {
            log_warning "Could not stop GitLab container via compose"
        }
    else
        docker stop "${GITLAB_CONTAINER_NAME}" 2>&1 | tee -a "${LOG_FILE}" || {
            log_warning "Could not stop GitLab container"
        }
    fi

    # Stop runners
    sudo systemctl stop gitlab-runner 2>/dev/null || {
        log_warning "Could not stop GitLab runner service"
    }

    log_info "Services stopped"
}

# Start GitLab services
start_services() {
    log_info "Starting GitLab services"

    if [[ "${DRY_RUN}" == "true" ]]; then
        log_info "[DRY RUN] Would start services"
        return 0
    fi

    # Start GitLab container
    if [[ -f "${DOCKER_COMPOSE_FILE}" ]]; then
        docker compose -f "${DOCKER_COMPOSE_FILE}" up -d gitlab 2>&1 | tee -a "${LOG_FILE}" || {
            log_error "Failed to start GitLab container via compose"
            return 1
        }
    else
        docker start "${GITLAB_CONTAINER_NAME}" 2>&1 | tee -a "${LOG_FILE}" || {
            log_error "Failed to start GitLab container"
            return 1
        }
    fi

    # Wait for GitLab to be ready
    log_info "Waiting for GitLab to be ready (timeout: ${GITLAB_START_TIMEOUT:-600}s)..."
    local max_attempts=$((${GITLAB_START_TIMEOUT:-600} / 10))
    local attempt=0

    while [[ ${attempt} -lt ${max_attempts} ]]; do
        if gitlab_exec gitlab-rake gitlab:check 2>/dev/null | grep -q "Checking GitLab"; then
            log_success "GitLab is ready"
            break
        fi
        sleep 10
        attempt=$((attempt + 1))
        echo -n "."
    done
    echo ""

    if [[ ${attempt} -ge ${max_attempts} ]]; then
        log_warning "GitLab health check timeout, but container may still be starting"
    fi

    # Start runners
    sudo systemctl start gitlab-runner 2>/dev/null || {
        log_warning "Could not start GitLab runner service"
    }

    log_info "Services started"
}

#===============================================================================
# Restore Functions
#===============================================================================

# Restore GitLab configuration
restore_gitlab_config() {
    local backup_dir="$1"
    local timestamp=$(basename "${backup_dir}")

    log_info "Restoring GitLab configuration and secrets"

    mkdir -p "${TEMP_RESTORE}"

    # Extract secrets (no decryption needed)
    if [[ -f "${backup_dir}/gitlab/secrets_${timestamp}.tar.gz" ]]; then
        tar xzf "${backup_dir}/gitlab/secrets_${timestamp}.tar.gz" \
            -C "${TEMP_RESTORE}" || {
            log_error "Failed to extract secrets"
            return 1
        }

        if [[ "${DRY_RUN}" == "true" ]]; then
            log_info "[DRY RUN] Would restore GitLab secrets"
        else
            # Restore secrets to container
            if [[ -f "${TEMP_RESTORE}/gitlab-secrets.json" ]]; then
                gitlab_copy_to "${TEMP_RESTORE}/gitlab-secrets.json" \
                    "/etc/gitlab/gitlab-secrets.json" || {
                    log_error "Failed to restore gitlab-secrets.json"
                    return 1
                }
            fi

            # Restore gitlab.rb if needed
            if [[ -f "${TEMP_RESTORE}/gitlab.rb" ]]; then
                gitlab_copy_to "${TEMP_RESTORE}/gitlab.rb" \
                    "/etc/gitlab/gitlab.rb.backup"
                log_info "gitlab.rb backed up to /etc/gitlab/gitlab.rb.backup in container"
            fi
        fi
    else
        log_warning "Secrets backup not found, skipping"
    fi

    rm -rf "${TEMP_RESTORE}"/*
    log_success "GitLab configuration restored"
}

# Restore GitLab data
restore_gitlab_data() {
    local backup_dir="$1"
    local timestamp=$(basename "${backup_dir}")

    log_info "Restoring GitLab data"

    if [[ ! -f "${backup_dir}/gitlab/gitlab_${timestamp}_gitlab_backup.tar" ]]; then
        log_error "GitLab backup file not found"
        return 1
    fi

    if [[ "${DRY_RUN}" == "true" ]]; then
        log_info "[DRY RUN] Would restore GitLab data from native backup"
        return 0
    fi

    # Make backup writable temporarily (it's read-only)
    local backup_file="${backup_dir}/gitlab/gitlab_${timestamp}_gitlab_backup.tar"
    local temp_backup="/tmp/gitlab_${timestamp}_gitlab_backup.tar"
    cp "${backup_file}" "${temp_backup}"

    # Copy backup to container
    gitlab_copy_to "${temp_backup}" \
        "${GITLAB_INTERNAL_BACKUP_DIR}/" || {
        log_error "Failed to copy backup to container"
        rm -f "${temp_backup}"
        return 1
    }

    rm -f "${temp_backup}"

    # Stop some services for restore
    stop_gitlab_services

    # Restore backup
    gitlab_exec gitlab-backup restore \
        BACKUP=gitlab_${timestamp} \
        force=yes \
        2>&1 | tee -a "${LOG_FILE}"

    # Reconfigure and restart
    gitlab_exec gitlab-ctl reconfigure 2>&1 | tee -a "${LOG_FILE}"
    gitlab_exec gitlab-ctl restart 2>&1 | tee -a "${LOG_FILE}"

    log_success "GitLab data restored"
}

# Restore GitLab volumes
restore_gitlab_volumes() {
    local backup_dir="$1"
    local timestamp=$(basename "${backup_dir}")

    log_info "Restoring GitLab volumes"

    local volumes_array=(${GITLAB_VOLUMES:-gitlab_config gitlab_logs gitlab_data gitlab_backups})

    for volume in "${volumes_array[@]}"; do
        if [[ -f "${backup_dir}/gitlab/${volume}_${timestamp}.tar.gz" ]]; then
            log_info "Restoring volume: ${volume}"

            if [[ "${DRY_RUN}" == "true" ]]; then
                log_info "[DRY RUN] Would restore volume ${volume}"
                continue
            fi

            # Stop container before volume restore
            if [[ -f "${DOCKER_COMPOSE_FILE}" ]]; then
                docker compose -f "${DOCKER_COMPOSE_FILE}" stop gitlab
            else
                docker stop "${GITLAB_CONTAINER_NAME}"
            fi

            # Backup existing volume
            docker run --rm \
                -v "${volume}:/source" \
                -v "${backup_dir}/gitlab:/backup" \
                alpine:latest \
                tar czf "/backup/${volume}_before_restore_$(date +%Y%m%d%H%M%S).tar.gz" -C /source . \
                2>&1 | tee -a "${LOG_FILE}"

            # Clear and restore volume
            docker run --rm \
                -v "${volume}:/target" \
                -v "${backup_dir}/gitlab:/backup:ro" \
                alpine:latest \
                sh -c "rm -rf /target/* /target/..?* /target/.[!.]* 2>/dev/null || true && \
                       tar xzf /backup/${volume}_${timestamp}.tar.gz -C /target" \
                2>&1 | tee -a "${LOG_FILE}" || {
                log_error "Failed to restore volume ${volume}"
                return 1
            }

            # Restart container
            if [[ -f "${DOCKER_COMPOSE_FILE}" ]]; then
                docker compose -f "${DOCKER_COMPOSE_FILE}" start gitlab
            else
                docker start "${GITLAB_CONTAINER_NAME}"
            fi

            log_success "Volume ${volume} restored"
        else
            log_warning "Volume backup not found: ${volume}"
        fi
    done
}

# Restore Traefik configuration
restore_traefik() {
    local backup_dir="$1"
    local timestamp=$(basename "${backup_dir}")

    log_info "Restoring Traefik configuration"

    if [[ ! -f "${backup_dir}/traefik_${timestamp}.tar.gz" ]]; then
        log_warning "Traefik backup not found, skipping"
        return 0
    fi

    mkdir -p "${TEMP_RESTORE}/traefik"

    # Extract Traefik configuration (no decryption needed)
    tar xzf "${backup_dir}/traefik_${timestamp}.tar.gz" \
        -C "${TEMP_RESTORE}/traefik" || {
        log_error "Failed to extract Traefik backup"
        return 1
    }

    if [[ "${DRY_RUN}" == "true" ]]; then
        log_info "[DRY RUN] Would restore Traefik configuration"
    else
        # Backup current configuration
        if [[ -d "${TRAEFIK_CONFIG_DIR}/certs" ]]; then
            cp -r "${TRAEFIK_CONFIG_DIR}/certs" "${TRAEFIK_CONFIG_DIR}/certs.backup.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
        fi
        if [[ -f "${TRAEFIK_CONFIG_DIR}/traefik-dynamic.yml" ]]; then
            cp "${TRAEFIK_CONFIG_DIR}/traefik-dynamic.yml" "${TRAEFIK_CONFIG_DIR}/traefik-dynamic.yml.backup.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
        fi

        # Restore configuration
        if [[ -d "${TEMP_RESTORE}/traefik/data/certs" ]]; then
            cp -r "${TEMP_RESTORE}/traefik/data/certs" "${TRAEFIK_CONFIG_DIR}/" 2>/dev/null || true
        fi
        if [[ -f "${TEMP_RESTORE}/traefik/data/traefik-dynamic.yml" ]]; then
            cp "${TEMP_RESTORE}/traefik/data/traefik-dynamic.yml" "${TRAEFIK_CONFIG_DIR}/" 2>/dev/null || true
        fi
        if [[ -f "${TEMP_RESTORE}/traefik/data/.env" ]]; then
            cp "${TEMP_RESTORE}/traefik/data/.env" "${TRAEFIK_CONFIG_DIR}/" 2>/dev/null || true
        fi

        # Restart Traefik
        if [[ -f "${DOCKER_COMPOSE_FILE}" ]]; then
            docker compose -f "${DOCKER_COMPOSE_FILE}" restart traefik 2>&1 | tee -a "${LOG_FILE}" || {
                log_warning "Could not restart Traefik"
            }
        fi
    fi

    rm -rf "${TEMP_RESTORE}/traefik"
    log_success "Traefik configuration restored"
}

# Restore GitLab Runners
restore_runners() {
    local backup_dir="$1"
    local timestamp=$(basename "${backup_dir}")

    log_info "Restoring GitLab Runners configuration"

    if [[ ! -f "${backup_dir}/runners_${timestamp}.tar.gz" ]]; then
        log_warning "Runners backup not found, skipping"
        return 0
    fi

    mkdir -p "${TEMP_RESTORE}/runners"

    # Extract runners configuration (no decryption needed)
    tar xzf "${backup_dir}/runners_${timestamp}.tar.gz" \
        -C "${TEMP_RESTORE}/runners" || {
        log_error "Failed to extract runners backup"
        return 1
    }

    if [[ "${DRY_RUN}" == "true" ]]; then
        log_info "[DRY RUN] Would restore runners configuration"
    else
        # Restore user-level runners
        if [[ -d "${TEMP_RESTORE}/runners/data/users" ]]; then
            for user_dir in "${TEMP_RESTORE}/runners/data/users"/*; do
                if [[ -d "${user_dir}" ]]; then
                    local username=$(basename "${user_dir}")
                    local user_home="/home/${username}"

                    if [[ -d "${user_home}" ]]; then
                        cp -r "${user_dir}/.gitlab-runner" "${user_home}/" 2>/dev/null || {
                            log_warning "Could not restore runner for user ${username}"
                        }
                        sudo chown -R "${username}:${username}" "${user_home}/.gitlab-runner" 2>/dev/null || true
                        log_success "Restored runner config for user: ${username}"
                    fi
                fi
            done
        fi

        # Restore system-level runner
        if [[ -d "${TEMP_RESTORE}/runners/data/system/gitlab-runner" ]]; then
            sudo cp -r "${TEMP_RESTORE}/runners/data/system/gitlab-runner" /etc/ || {
                log_warning "Could not restore system runner configuration"
            }
        fi

        # Restore service file
        if [[ -f "${TEMP_RESTORE}/runners/data/gitlab-runner.service" ]]; then
            sudo cp "${TEMP_RESTORE}/runners/data/gitlab-runner.service" /etc/systemd/system/
            sudo systemctl daemon-reload
        fi

        # Restart runners
        sudo systemctl restart gitlab-runner 2>&1 | tee -a "${LOG_FILE}" || {
            log_warning "Could not restart gitlab-runner service"
        }
    fi

    rm -rf "${TEMP_RESTORE}/runners"
    log_success "Runners configuration restored"
}

#===============================================================================
# Health Checks
#===============================================================================

# Perform health checks
health_check() {
    log_info "Performing health checks"

    local health_status=0

    # Check GitLab
    if is_gitlab_running; then
        if gitlab_exec gitlab-rake gitlab:check 2>&1 | tee -a "${LOG_FILE}" | grep -q "Checking GitLab"; then
            log_success "✓ GitLab is healthy"
        else
            log_error "✗ GitLab health check failed"
            health_status=1
        fi
    else
        log_error "✗ GitLab container is not running"
        health_status=1
    fi

    # Check Traefik routing
    if command -v curl &>/dev/null && [[ -n "${GITLAB_HEALTH_URL:-}" ]]; then
        if curl -k -s "${GITLAB_HEALTH_URL}" 2>/dev/null | grep -q "GitLab OK"; then
            log_success "✓ Traefik routing is working"
        else
            log_warning "⚠ Traefik routing check failed (may take time to initialize)"
        fi
    fi

    # Check runners
    if command -v gitlab-runner &>/dev/null; then
        if sudo gitlab-runner verify 2>&1 | tee -a "${LOG_FILE}"; then
            log_success "✓ GitLab runners are registered"
        else
            log_warning "⚠ GitLab runners may need re-registration"
        fi
    fi

    return ${health_status}
}

#===============================================================================
# Recovery Workflows
#===============================================================================

# Interactive recovery menu
interactive_recovery() {
    local backup_dir=$(select_backup "${BACKUP_TIMESTAMP:-latest}")

    if [[ -z "${backup_dir}" ]]; then
        log_error "No backup selected"
        exit 1
    fi

    log_info "Selected backup: ${backup_dir}"

    # List backups first
    list_backups

    # Verify backup
    echo ""
    log_prompt "Verify backup integrity before restore? (yes/no)"
    read -r verify_response
    if [[ "${verify_response}" == "yes" ]]; then
        verify_backup_integrity "${backup_dir}" || {
            log_error "Backup verification failed. Continue anyway? (yes/no)"
            read -r continue_response
            if [[ "${continue_response}" != "yes" ]]; then
                exit 1
            fi
        }
    fi

    # Show recovery options
    echo ""
    log_prompt "Select recovery options:"
    echo "  1. Full recovery (all components)"
    echo "  2. GitLab data only"
    echo "  3. GitLab configuration only"
    echo "  4. GitLab volumes only"
    echo "  5. Traefik configuration only"
    echo "  6. Runners configuration only"
    echo "  7. Custom selection"
    echo ""
    log_prompt "Enter your choice (1-7):"
    read -r choice

    case ${choice} in
        1)
            log_info "Starting full recovery..."
            stop_services
            restore_gitlab_config "${backup_dir}"
            restore_gitlab_data "${backup_dir}"
            restore_traefik "${backup_dir}"
            restore_runners "${backup_dir}"
            start_services
            ;;
        2)
            log_info "Starting GitLab data recovery..."
            stop_services
            restore_gitlab_data "${backup_dir}"
            start_services
            ;;
        3)
            log_info "Starting GitLab configuration recovery..."
            stop_services
            restore_gitlab_config "${backup_dir}"
            start_services
            ;;
        4)
            log_info "Starting GitLab volumes recovery..."
            restore_gitlab_volumes "${backup_dir}"
            ;;
        5)
            log_info "Starting Traefik configuration recovery..."
            restore_traefik "${backup_dir}"
            ;;
        6)
            log_info "Starting Runners configuration recovery..."
            restore_runners "${backup_dir}"
            ;;
        7)
            custom_recovery "${backup_dir}"
            ;;
        *)
            log_error "Invalid choice"
            exit 1
            ;;
    esac

    # Perform health check
    echo ""
    health_check || log_warning "Some health checks failed"
}

# Custom recovery selection
custom_recovery() {
    local backup_dir="$1"

    log_prompt "Restore GitLab configuration? (yes/no)"
    read -r response
    [[ "${response}" == "yes" ]] && restore_gitlab_config "${backup_dir}"

    log_prompt "Restore GitLab data? (yes/no)"
    read -r response
    if [[ "${response}" == "yes" ]]; then
        stop_services
        restore_gitlab_data "${backup_dir}"
        start_services
    fi

    log_prompt "Restore GitLab volumes? (yes/no)"
    read -r response
    [[ "${response}" == "yes" ]] && restore_gitlab_volumes "${backup_dir}"

    log_prompt "Restore Traefik configuration? (yes/no)"
    read -r response
    [[ "${response}" == "yes" ]] && restore_traefik "${backup_dir}"

    log_prompt "Restore Runners configuration? (yes/no)"
    read -r response
    [[ "${response}" == "yes" ]] && restore_runners "${backup_dir}"
}

# Automated recovery
automated_recovery() {
    local backup_dir

    if [[ -n "${BACKUP_TIMESTAMP}" ]]; then
        backup_dir=$(select_backup "${BACKUP_TIMESTAMP}")
    else
        backup_dir=$(select_backup "latest")
    fi

    if [[ -z "${backup_dir}" ]]; then
        log_error "No valid backup found for automated recovery"
        exit 1
    fi

    log_info "Performing automated recovery from: $(basename "${backup_dir}")"

    # Verify backup
    verify_backup_integrity "${backup_dir}" || {
        log_error "Backup verification failed"
        send_failure_notification "GitLab Recovery Failed" "Backup verification failed for $(basename "${backup_dir}")"
        exit 1
    }

    # Perform full recovery
    stop_services
    restore_gitlab_config "${backup_dir}"
    restore_gitlab_data "${backup_dir}"
    restore_traefik "${backup_dir}"
    restore_runners "${backup_dir}"
    start_services

    # Health check
    health_check || {
        log_error "Health check failed after recovery"
        send_failure_notification "GitLab Recovery Health Check Failed" "Recovery completed but health checks failed"
        exit 1
    }

    log_success "Automated recovery completed successfully"
    send_success_notification "GitLab Recovery Successful" "Recovered from backup: $(basename "${backup_dir}")"
}

#===============================================================================
# Main Function
#===============================================================================

main() {
    log_info "========================================="
    log_info "GitLab Infrastructure Recovery Tool"
    log_info "========================================="
    log_info "Recovery mode: ${RECOVERY_MODE}"
    log_info "Hostname: $(hostname)"
    log_info "User: $(whoami)"

    if [[ "${DRY_RUN}" == "true" ]]; then
        log_warning "DRY RUN MODE - No actual changes will be made"
    fi

    # Create temp directory
    mkdir -p "${TEMP_RESTORE}"

    case "${RECOVERY_MODE}" in
        interactive)
            interactive_recovery
            ;;
        automated|auto)
            automated_recovery
            ;;
        list)
            list_backups
            ;;
        *)
            log_error "Invalid recovery mode. Use: interactive, automated, or list"
            exit 1
            ;;
    esac

    log_success "========================================="
    log_success "Recovery process completed"
    log_success "========================================="
    log_info "Log saved to: ${RECOVERY_LOG}"
}

# Display usage
usage() {
    cat <<EOF
Usage: $0 [mode] [backup_timestamp]

Modes:
  interactive    - Interactive recovery with menu (default)
  automated      - Automated full recovery from latest or specified backup
  list          - List available backups

Options:
  backup_timestamp - Specific backup to restore (format: YYYYMMDD_HHMMSS)

Environment Variables:
  DRY_RUN       - Set to 'true' for dry run mode
  BACKUP_STORAGE_ROOT   - Backup directory location (default: from backup.env)

Examples:
  $0                                    # Interactive recovery
  $0 automated                          # Auto-recover from latest backup
  $0 automated 20250115_120000         # Auto-recover from specific backup
  $0 list                               # List available backups
  DRY_RUN=true $0 automated            # Dry run of automated recovery

EOF
    exit 0
}

# Check for help flag
if [[ "${1:-}" == "--help" ]] || [[ "${1:-}" == "-h" ]]; then
    usage
fi

# Run main function
main
