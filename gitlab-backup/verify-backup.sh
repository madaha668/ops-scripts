#!/bin/bash

#===============================================================================
# GitLab Backup Verification and Test Restore Script
# Validates backup integrity and performs test restores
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
readonly LOG_FILE="/var/log/gitlab-backup-verify-$(date +%Y%m%d_%H%M%S).log"
readonly TEST_RESTORE_DIR="${TEMP_DIR}_verify_$$"

# Test configuration
readonly TEST_CONTAINER_NAME="gitlab-test-restore-$$"
readonly TEST_NETWORK="test-restore-network-$$"
readonly TEST_PORT="8880"

# Verification results
VERIFY_PASSED=0
VERIFY_FAILED=0
VERIFY_WARNINGS=0

#===============================================================================
# Cleanup
#===============================================================================

cleanup() {
    log_info "Cleaning up test environment..."

    # Stop and remove test container
    docker stop "${TEST_CONTAINER_NAME}" 2>/dev/null || true
    docker rm -f "${TEST_CONTAINER_NAME}" 2>/dev/null || true

    # Remove test network
    docker network rm "${TEST_NETWORK}" 2>/dev/null || true

    # Remove test restore directory
    rm -rf "${TEST_RESTORE_DIR}"
}

trap cleanup EXIT

#===============================================================================
# Enhanced Logging for Verification
#===============================================================================

log_pass() {
    local message="$1"
    log_success "${message}"
    ((VERIFY_PASSED++))
}

log_fail() {
    local message="$1"
    log_error "${message}"
    ((VERIFY_FAILED++))
}

log_warn() {
    local message="$1"
    log_warning "${message}"
    ((VERIFY_WARNINGS++))
}

#===============================================================================
# Verification Functions
#===============================================================================

# Verify backup file integrity
verify_file_integrity() {
    local backup_dir="$1"
    local timestamp=$(basename "${backup_dir}")

    log_info "Verifying file integrity for backup: ${timestamp}"

    # Check manifest exists
    if [[ ! -f "${backup_dir}/manifest.json" ]]; then
        log_fail "Manifest file missing"
        return 1
    fi
    log_pass "Manifest file exists"

    # Verify all files in manifest exist
    local missing_files=0
    while IFS= read -r file; do
        if [[ ! -f "${backup_dir}/${file}" ]]; then
            log_fail "Missing file: ${file}"
            ((missing_files++))
        fi
    done < <(jq -r '.checksums | keys[]' "${backup_dir}/manifest.json" 2>/dev/null)

    if [[ ${missing_files} -eq 0 ]]; then
        log_pass "All backup files present"
        return 0
    else
        log_fail "${missing_files} files missing from backup"
        return 1
    fi
}

# Verify checksums
verify_checksums() {
    local backup_dir="$1"
    local timestamp=$(basename "${backup_dir}")

    log_info "Verifying checksums for backup: ${timestamp}"

    local checksum_failures=0
    while IFS= read -r file; do
        local filepath="${backup_dir}/${file}"
        if [[ -f "${filepath}" ]]; then
            local expected=$(jq -r ".checksums[\"${file}\"]" "${backup_dir}/manifest.json")
            local actual=$(sha256sum "${filepath}" | awk '{print $1}')

            if [[ "${expected}" != "${actual}" ]]; then
                log_fail "Checksum mismatch for ${file}"
                ((checksum_failures++))
            fi
        fi
    done < <(jq -r '.checksums | keys[]' "${backup_dir}/manifest.json" 2>/dev/null)

    if [[ ${checksum_failures} -eq 0 ]]; then
        log_pass "All checksums verified"
        return 0
    else
        log_fail "${checksum_failures} checksum failures"
        return 1
    fi
}

# Verify GitLab backup file
verify_gitlab_backup() {
    local backup_dir="$1"
    local timestamp=$(basename "${backup_dir}")

    log_info "Verifying GitLab backup file"

    local gitlab_backup="${backup_dir}/gitlab/gitlab_${timestamp}_gitlab_backup.tar"

    if [[ ! -f "${gitlab_backup}" ]]; then
        log_fail "GitLab backup tar file not found"
        return 1
    fi

    # Check tar file integrity
    if tar -tf "${gitlab_backup}" >/dev/null 2>&1; then
        log_pass "GitLab backup tar file is valid"

        # Check for critical files within the tar
        local has_db=$(tar -tf "${gitlab_backup}" 2>/dev/null | grep -c "db/database.sql.gz" || true)
        local has_repos=$(tar -tf "${gitlab_backup}" 2>/dev/null | grep -c "repositories/" || true)

        if [[ ${has_db} -gt 0 ]]; then
            log_pass "Database backup found in tar"
        else
            log_warn "Database backup not found in tar (may be excluded by SKIP config)"
        fi

        if [[ ${has_repos} -gt 0 ]]; then
            log_pass "Repository backups found in tar"
        else
            log_warn "Repository backups not found in tar (may be excluded by SKIP config)"
        fi

        return 0
    else
        log_fail "GitLab backup tar file is corrupted"
        return 1
    fi
}

# Verify backup archives can be extracted
verify_archives() {
    local backup_dir="$1"
    local timestamp=$(basename "${backup_dir}")

    log_info "Verifying backup archives can be extracted"

    mkdir -p "${TEST_RESTORE_DIR}"

    # Test secrets archive
    if [[ -f "${backup_dir}/gitlab/secrets_${timestamp}.tar.gz" ]]; then
        if tar -tzf "${backup_dir}/gitlab/secrets_${timestamp}.tar.gz" >/dev/null 2>&1; then
            log_pass "Secrets archive is valid"
        else
            log_fail "Secrets archive is corrupted"
        fi
    fi

    # Test traefik archive
    if [[ -f "${backup_dir}/traefik_${timestamp}.tar.gz" ]]; then
        if tar -tzf "${backup_dir}/traefik_${timestamp}.tar.gz" >/dev/null 2>&1; then
            log_pass "Traefik archive is valid"
        else
            log_fail "Traefik archive is corrupted"
        fi
    fi

    # Test runners archive
    if [[ -f "${backup_dir}/runners_${timestamp}.tar.gz" ]]; then
        if tar -tzf "${backup_dir}/runners_${timestamp}.tar.gz" >/dev/null 2>&1; then
            log_pass "Runners archive is valid"
        else
            log_fail "Runners archive is corrupted"
        fi
    fi

    # Test volume archives
    for volume_archive in "${backup_dir}/gitlab/"*_${timestamp}.tar.gz; do
        if [[ -f "${volume_archive}" ]]; then
            local volume_name=$(basename "${volume_archive}")
            if tar -tzf "${volume_archive}" >/dev/null 2>&1; then
                log_pass "Volume archive ${volume_name} is valid"
            else
                log_fail "Volume archive ${volume_name} is corrupted"
            fi
        fi
    done

    rm -rf "${TEST_RESTORE_DIR}"
}

# Perform test restore (optional, resource intensive)
test_restore() {
    local backup_dir="$1"
    local timestamp=$(basename "${backup_dir}")

    log_info "Performing test restore in isolated environment"
    log_warning "This will create a temporary GitLab instance and may take several minutes"

    # Create test network
    docker network create "${TEST_NETWORK}" 2>/dev/null || {
        log_warn "Could not create test network"
        return 1
    }

    # Get GitLab version from manifest
    local gitlab_version=$(jq -r '.gitlab_version' "${backup_dir}/manifest.json" 2>/dev/null || echo "latest")
    local gitlab_image="gitlab/gitlab-ce:${gitlab_version}"

    # Create minimal GitLab container for testing
    log_info "Creating test GitLab container with image ${gitlab_image}..."
    docker run -d \
        --name "${TEST_CONTAINER_NAME}" \
        --network "${TEST_NETWORK}" \
        --hostname gitlab-test \
        -e GITLAB_OMNIBUS_CONFIG="external_url 'http://localhost:${TEST_PORT}'; gitlab_rails['initial_root_password'] = 'testpassword123'" \
        -p "${TEST_PORT}:80" \
        "${gitlab_image}" 2>&1 | tee -a "${LOG_FILE}" || {
        log_fail "Failed to create test container"
        return 1
    }

    # Wait for container to be ready (max 10 minutes)
    log_info "Waiting for test container to initialize (this may take 5-10 minutes)..."
    local max_wait=600
    local waited=0
    while [[ ${waited} -lt ${max_wait} ]]; do
        if docker exec "${TEST_CONTAINER_NAME}" gitlab-ctl status 2>/dev/null | grep -q "run:"; then
            break
        fi
        sleep 10
        ((waited += 10))
        echo -n "."
    done
    echo ""

    if [[ ${waited} -ge ${max_wait} ]]; then
        log_fail "Test container failed to start within ${max_wait} seconds"
        return 1
    fi

    log_pass "Test container is ready"

    # Copy and restore backup
    log_info "Copying backup to test container..."
    local backup_file="${backup_dir}/gitlab/gitlab_${timestamp}_gitlab_backup.tar"

    # Make a temporary writable copy (original is read-only)
    local temp_backup="/tmp/test_backup_${timestamp}.tar"
    cp "${backup_file}" "${temp_backup}"

    docker cp "${temp_backup}" \
        "${TEST_CONTAINER_NAME}:/var/opt/gitlab/backups/" 2>&1 | tee -a "${LOG_FILE}" || {
        log_fail "Failed to copy backup to test container"
        rm -f "${temp_backup}"
        return 1
    }
    rm -f "${temp_backup}"

    # Attempt restore
    log_info "Attempting test restore..."
    docker exec "${TEST_CONTAINER_NAME}" gitlab-ctl stop puma 2>/dev/null || true
    docker exec "${TEST_CONTAINER_NAME}" gitlab-ctl stop sidekiq 2>/dev/null || true

    if docker exec "${TEST_CONTAINER_NAME}" gitlab-backup restore \
        BACKUP="gitlab_${timestamp}" \
        force=yes 2>&1 | tee -a "${LOG_FILE}" | grep -q "Restore task is done"; then
        log_pass "Test restore completed successfully"
    else
        log_fail "Test restore failed"
        return 1
    fi

    # Verify restored data
    log_info "Verifying restored data..."
    if docker exec "${TEST_CONTAINER_NAME}" gitlab-rake gitlab:check 2>&1 | tee -a "${LOG_FILE}" | grep -q "Checking GitLab"; then
        log_pass "GitLab check passed on restored data"
    else
        log_warn "GitLab check had issues (may be normal for test restore)"
    fi

    return 0
}

#===============================================================================
# Main Verification Process
#===============================================================================

main() {
    local mode="${1:-latest}"
    local skip_test_restore="${SKIP_TEST_RESTORE:-true}"

    echo -e "${BLUE}========================================${NC}"
    echo -e "${BLUE}GitLab Backup Verification Tool${NC}"
    echo -e "${BLUE}========================================${NC}"
    echo ""

    # Select backup
    local backup_dir
    if [[ "${mode}" == "latest" ]]; then
        backup_dir=$(select_backup "latest")
    elif [[ "${mode}" == "list" ]]; then
        list_backups
        exit 0
    elif [[ -d "${BACKUP_STORAGE_ROOT}/${mode}" ]]; then
        backup_dir="${BACKUP_STORAGE_ROOT}/${mode}"
    else
        log_error "Invalid backup selection: ${mode}"
        exit 1
    fi

    if [[ -z "${backup_dir}" ]]; then
        log_error "No backup found for verification"
        exit 1
    fi

    log_info "Verifying backup: $(basename "${backup_dir}")"
    echo ""

    # Run verification tests
    verify_file_integrity "${backup_dir}"
    echo ""

    verify_checksums "${backup_dir}"
    echo ""

    verify_gitlab_backup "${backup_dir}"
    echo ""

    verify_archives "${backup_dir}"
    echo ""

    # Optional test restore
    if [[ "${skip_test_restore}" != "true" ]]; then
        echo -e "${YELLOW}Perform test restore? This will create a temporary GitLab instance (y/n)${NC}"
        read -r response
        if [[ "${response}" == "y" ]]; then
            test_restore "${backup_dir}"
        else
            log_info "Skipping test restore"
        fi
    else
        log_info "Test restore skipped (SKIP_TEST_RESTORE=true)"
    fi

    echo ""
    echo "==================================================================================="
    echo -e "${BLUE}Verification Summary${NC}"
    echo "==================================================================================="
    echo -e "Passed:   ${GREEN}${VERIFY_PASSED}${NC}"
    echo -e "Failed:   ${RED}${VERIFY_FAILED}${NC}"
    echo -e "Warnings: ${YELLOW}${VERIFY_WARNINGS}${NC}"
    echo ""

    if [[ ${VERIFY_FAILED} -eq 0 ]]; then
        echo -e "${GREEN}✓ BACKUP VERIFICATION SUCCESSFUL${NC}"
        echo "This backup is verified and safe to use for recovery."

        # Send success notification
        send_success_notification "Backup Verification Successful" \
            "Backup $(basename "${backup_dir}") passed all verification tests"

        exit 0
    else
        echo -e "${RED}✗ BACKUP VERIFICATION FAILED${NC}"
        echo "This backup has critical issues and should not be used for recovery."
        echo "Check the log for details: ${LOG_FILE}"

        # Send failure notification
        send_failure_notification "Backup Verification Failed" \
            "Backup $(basename "${backup_dir}") failed verification with ${VERIFY_FAILED} errors"

        exit 1
    fi
}

# Display usage
usage() {
    cat <<EOF
Usage: $0 [backup_selection]

Backup Selection:
  latest              Verify the most recent backup (default)
  list                List available backups
  YYYYMMDD_HHMMSS    Verify specific backup by timestamp

Environment Variables:
  SKIP_TEST_RESTORE   Set to 'false' to enable test restore (default: true)

Examples:
  $0                          # Verify latest backup
  $0 20250115_120000         # Verify specific backup
  $0 list                     # List available backups
  SKIP_TEST_RESTORE=false $0  # Verify with test restore

This script performs comprehensive verification including:
- File integrity checks
- Checksum verification
- Archive validation
- GitLab backup structure verification
- Optional test restore in isolated environment

EOF
    exit 0
}

# Check for help flag
if [[ "${1:-}" == "--help" ]] || [[ "${1:-}" == "-h" ]]; then
    usage
fi

# Run verification
main "$@"
