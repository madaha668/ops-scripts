#!/bin/bash

#===============================================================================
# GitLab Backup Monitoring Script
# Monitors backup health, status, and provides alerting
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

# Exit codes
EXIT_OK=0
EXIT_WARNING=1
EXIT_CRITICAL=2
EXIT_UNKNOWN=3

# Current status
OVERALL_STATUS=${EXIT_OK}
STATUS_MESSAGE=""

#===============================================================================
# Status Tracking
#===============================================================================

add_status() {
    local level=$1
    local message="$2"

    STATUS_MESSAGE="${STATUS_MESSAGE}${message}\n"

    if [[ ${level} -gt ${OVERALL_STATUS} ]]; then
        OVERALL_STATUS=${level}
    fi
}

#===============================================================================
# Monitoring Checks
#===============================================================================

check_latest_backup() {
    echo -e "${BLUE}Checking latest backup...${NC}"

    local latest_backup=$(ls -1d "${BACKUP_STORAGE_ROOT}"/20* 2>/dev/null | sort -r | head -n1)

    if [[ -z "${latest_backup}" ]]; then
        add_status ${EXIT_CRITICAL} "CRITICAL: No backups found in ${BACKUP_STORAGE_ROOT}"
        return
    fi

    local backup_timestamp=$(basename "${latest_backup}")

    # Parse timestamp: YYYYMMDD_HHMMSS
    local backup_date_part="${backup_timestamp:0:8}"
    local backup_time_part="${backup_timestamp:9:6}"

    # Convert to epoch (format: YYYYMMDD HHMMSS)
    local backup_datetime="${backup_date_part:0:4}-${backup_date_part:4:2}-${backup_date_part:6:2} ${backup_time_part:0:2}:${backup_time_part:2:2}:${backup_time_part:4:2}"
    local backup_epoch=$(date -d "${backup_datetime}" +%s 2>/dev/null || echo 0)
    local current_epoch=$(date +%s)
    local age_hours=$(( (current_epoch - backup_epoch) / 3600 ))

    local max_age=${MAX_BACKUP_AGE_HOURS:-26}
    if [[ ${age_hours} -gt ${max_age} ]]; then
        add_status ${EXIT_CRITICAL} "CRITICAL: Latest backup is ${age_hours} hours old (threshold: ${max_age}h)"
    else
        add_status ${EXIT_OK} "OK: Latest backup is ${age_hours} hours old (${backup_timestamp})"
    fi

    # Check backup size
    local backup_size_bytes=$(du -sb "${latest_backup}" 2>/dev/null | cut -f1)
    local backup_size_gb=$(echo "scale=2; ${backup_size_bytes} / 1073741824" | bc)

    local min_size=${MIN_BACKUP_SIZE_GB:-1}
    if (( $(echo "${backup_size_gb} < ${min_size}" | bc -l) )); then
        add_status ${EXIT_WARNING} "WARNING: Backup size is ${backup_size_gb}GB (minimum: ${min_size}GB)"
    else
        add_status ${EXIT_OK} "OK: Backup size is ${backup_size_gb}GB"
    fi

    # Check manifest
    if [[ -f "${latest_backup}/manifest.json" ]]; then
        local components_ok=$(jq -r '.components | to_entries[] | select(.value == true or .value > 0) | .key' "${latest_backup}/manifest.json" 2>/dev/null | wc -l)
        if [[ ${components_ok} -gt 0 ]]; then
            add_status ${EXIT_OK} "OK: Backup manifest valid with ${components_ok} components"
        else
            add_status ${EXIT_WARNING} "WARNING: Backup manifest shows no valid components"
        fi
    else
        add_status ${EXIT_WARNING} "WARNING: Backup manifest missing"
    fi

    # Check if backup is read-only
    local first_file=$(find "${latest_backup}" -type f 2>/dev/null | head -n1)
    if [[ -n "${first_file}" ]]; then
        local perms=$(stat -c %a "${first_file}")
        if [[ "${perms}" == "440" ]] || [[ "${perms}" == "400" ]]; then
            add_status ${EXIT_OK} "OK: Backup files are read-only"
        else
            add_status ${EXIT_WARNING} "WARNING: Backup files are not read-only (perms: ${perms})"
        fi
    fi
}

check_backup_service() {
    echo -e "${BLUE}Checking backup service...${NC}"

    # Check if systemd service exists
    if ! systemctl list-unit-files | grep -q "gitlab-backup.timer"; then
        add_status ${EXIT_WARNING} "WARNING: gitlab-backup.timer not found (systemd service may not be installed)"
        return
    fi

    # Check timer status
    if systemctl is-enabled gitlab-backup.timer &>/dev/null; then
        add_status ${EXIT_OK} "OK: Backup timer is enabled"
    else
        add_status ${EXIT_WARNING} "WARNING: Backup timer is not enabled"
    fi

    if systemctl is-active gitlab-backup.timer &>/dev/null; then
        add_status ${EXIT_OK} "OK: Backup timer is active"

        # Get next run time
        local next_run=$(systemctl show gitlab-backup.timer --property=NextElapseUSecRealtime --value 2>/dev/null)
        if [[ -n "${next_run}" ]] && [[ "${next_run}" != "0" ]] && [[ "${next_run}" != "n/a" ]]; then
            local next_run_epoch=$((next_run / 1000000))
            local next_run_date=$(date -d "@${next_run_epoch}" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "unknown")
            add_status ${EXIT_OK} "OK: Next backup scheduled for ${next_run_date}"
        fi
    else
        add_status ${EXIT_CRITICAL} "CRITICAL: Backup timer is not active"
    fi

    # Check last service run
    if systemctl list-units --all | grep -q "gitlab-backup.service"; then
        local last_status=$(systemctl show gitlab-backup.service --property=Result --value 2>/dev/null)
        case "${last_status}" in
            success)
                add_status ${EXIT_OK} "OK: Last backup service run was successful"
                ;;
            ""|inactive)
                add_status ${EXIT_OK} "OK: Backup service is ready (not yet run)"
                ;;
            *)
                add_status ${EXIT_CRITICAL} "CRITICAL: Last backup service failed with status: ${last_status}"
                ;;
        esac
    fi
}

check_disk_space() {
    echo -e "${BLUE}Checking disk space...${NC}"

    if [[ ! -d "${BACKUP_STORAGE_ROOT}" ]]; then
        add_status ${EXIT_CRITICAL} "CRITICAL: Backup storage directory does not exist: ${BACKUP_STORAGE_ROOT}"
        return
    fi

    local backup_disk=$(df "${BACKUP_STORAGE_ROOT}" 2>/dev/null | tail -1)
    local used_percent=$(echo "${backup_disk}" | awk '{print $5}' | sed 's/%//')
    local available_gb=$(echo "scale=2; $(echo "${backup_disk}" | awk '{print $4}') / 1048576" | bc)

    if [[ ${used_percent} -gt 90 ]]; then
        add_status ${EXIT_CRITICAL} "CRITICAL: Backup disk is ${used_percent}% full"
    elif [[ ${used_percent} -gt 80 ]]; then
        add_status ${EXIT_WARNING} "WARNING: Backup disk is ${used_percent}% full"
    else
        add_status ${EXIT_OK} "OK: Backup disk is ${used_percent}% full"
    fi

    if (( $(echo "${available_gb} < 10" | bc -l) )); then
        add_status ${EXIT_CRITICAL} "CRITICAL: Only ${available_gb}GB available on backup disk"
    elif (( $(echo "${available_gb} < 50" | bc -l) )); then
        add_status ${EXIT_WARNING} "WARNING: Only ${available_gb}GB available on backup disk"
    else
        add_status ${EXIT_OK} "OK: ${available_gb}GB available on backup disk"
    fi
}

check_gitlab_health() {
    echo -e "${BLUE}Checking GitLab health...${NC}"

    if is_gitlab_running; then
        add_status ${EXIT_OK} "OK: GitLab container is running"

        # Check GitLab health endpoint
        if [[ -n "${GITLAB_HEALTH_URL:-}" ]] && command -v curl &>/dev/null; then
            if curl -k -s --max-time 5 "${GITLAB_HEALTH_URL}" 2>/dev/null | grep -q "GitLab OK"; then
                add_status ${EXIT_OK} "OK: GitLab health check passed"
            else
                add_status ${EXIT_WARNING} "WARNING: GitLab health check failed"
            fi
        fi
    else
        add_status ${EXIT_CRITICAL} "CRITICAL: GitLab container is not running"
    fi
}

check_recent_logs() {
    echo -e "${BLUE}Checking recent backup logs...${NC}"

    local log_dir="${BACKUP_STORAGE_ROOT}/logs"

    if [[ ! -d "${log_dir}" ]]; then
        add_status ${EXIT_WARNING} "WARNING: Backup logs directory not found"
        return
    fi

    local latest_log=$(ls -1t "${log_dir}"/backup_*.log 2>/dev/null | head -n1)

    if [[ -z "${latest_log}" ]]; then
        add_status ${EXIT_WARNING} "WARNING: No backup logs found"
        return
    fi

    # Check for errors in latest log
    local error_count=$(grep -c "\[ERROR\]" "${latest_log}" 2>/dev/null || echo 0)
    local warning_count=$(grep -c "\[WARN\]" "${latest_log}" 2>/dev/null || echo 0)

    if [[ ${error_count} -gt 0 ]]; then
        add_status ${EXIT_CRITICAL} "CRITICAL: ${error_count} errors found in latest backup log"
    elif [[ ${warning_count} -gt 5 ]]; then
        add_status ${EXIT_WARNING} "WARNING: ${warning_count} warnings found in latest backup log"
    else
        add_status ${EXIT_OK} "OK: Latest backup log looks clean (${warning_count} warnings)"
    fi
}

#===============================================================================
# Display Functions
#===============================================================================

display_backup_stats() {
    echo ""
    echo -e "${BLUE}Backup Statistics:${NC}"
    echo "=================="

    local backup_count=$(ls -1d "${BACKUP_STORAGE_ROOT}"/20* 2>/dev/null | wc -l)
    echo "Total backups: ${backup_count}"

    if [[ ${backup_count} -gt 0 ]]; then
        local total_size=$(du -sh "${BACKUP_STORAGE_ROOT}" 2>/dev/null | cut -f1)
        echo "Total size: ${total_size}"

        local oldest_backup=$(ls -1d "${BACKUP_STORAGE_ROOT}"/20* 2>/dev/null | sort | head -n1 | xargs basename)
        local newest_backup=$(ls -1d "${BACKUP_STORAGE_ROOT}"/20* 2>/dev/null | sort -r | head -n1 | xargs basename)

        echo "Oldest backup: ${oldest_backup}"
        echo "Newest backup: ${newest_backup}"

        # Show recent backup history
        echo ""
        echo "Recent backups:"
        ls -1d "${BACKUP_STORAGE_ROOT}"/20* 2>/dev/null | sort -r | head -5 | while read -r backup_dir; do
            local timestamp=$(basename "${backup_dir}")
            local size=$(du -sh "${backup_dir}" 2>/dev/null | cut -f1)
            local manifest="${backup_dir}/manifest.json"

            if [[ -f "${manifest}" ]]; then
                local components=$(jq -r '.components | to_entries[] | select(.value == true or .value > 0) | .key' "${manifest}" 2>/dev/null | wc -l)
                echo "  ${timestamp} - ${size} - ${components} components"
            else
                echo "  ${timestamp} - ${size} - manifest missing"
            fi
        done
    fi
}

generate_report() {
    local report_file="/tmp/gitlab-backup-report-$(date +%Y%m%d_%H%M%S).txt"

    {
        echo "GitLab Backup Monitoring Report"
        echo "Generated: $(date)"
        echo "================================"
        echo ""
        echo "Status Summary:"
        echo -e "${STATUS_MESSAGE}"
        echo ""
        display_backup_stats
        echo ""
        echo "System Information:"
        echo "  Hostname: $(hostname)"
        echo "  User: $(whoami)"
        echo "  Backup root: ${BACKUP_STORAGE_ROOT}"
        echo "  Docker version: $(docker --version)"
        echo "  GitLab container: ${GITLAB_CONTAINER_NAME}"
        echo "  GitLab version: $(get_gitlab_version)"
        echo ""
        if systemctl list-units --all | grep -q "gitlab-backup.service"; then
            echo "Recent backup service logs:"
            journalctl -u gitlab-backup.service -n 20 --no-pager 2>/dev/null || echo "  (systemd logs not available)"
        fi
    } > "${report_file}"

    echo ""
    echo -e "${GREEN}Report saved to: ${report_file}${NC}"
}

#===============================================================================
# Main Monitoring Flow
#===============================================================================

main() {
    echo -e "${GREEN}GitLab Backup Monitoring${NC}"
    echo "========================"
    echo "Timestamp: $(date)"
    echo "Hostname: $(hostname)"
    echo ""

    # Run all checks
    check_latest_backup
    echo ""

    check_backup_service
    echo ""

    check_disk_space
    echo ""

    check_gitlab_health
    echo ""

    check_recent_logs
    echo ""

    # Display statistics
    display_backup_stats

    # Display overall status
    echo ""
    echo "Status Summary:"
    echo "==============="
    echo -e "${STATUS_MESSAGE}"

    # Set exit code and display status
    case ${OVERALL_STATUS} in
        ${EXIT_OK})
            echo -e "${GREEN}Overall Status: OK${NC}"
            ;;
        ${EXIT_WARNING})
            echo -e "${YELLOW}Overall Status: WARNING${NC}"
            # Send warning notification
            send_email_alert "Backup Monitoring WARNING" \
                "$(echo -e "${STATUS_MESSAGE}")" "high"
            ;;
        ${EXIT_CRITICAL})
            echo -e "${RED}Overall Status: CRITICAL${NC}"
            # Send critical notification
            send_failure_notification "Backup Monitoring CRITICAL" \
                "$(echo -e "${STATUS_MESSAGE}")"
            ;;
        *)
            echo -e "${RED}Overall Status: UNKNOWN${NC}"
            ;;
    esac

    # Generate report if requested
    if [[ "${1:-}" == "--report" ]]; then
        generate_report
    fi

    exit ${OVERALL_STATUS}
}

# Display usage
usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

Options:
  --report    Generate detailed report file
  --help      Show this help message

Exit codes:
  0 - OK: Everything is working correctly
  1 - WARNING: Non-critical issues detected
  2 - CRITICAL: Critical issues requiring attention
  3 - UNKNOWN: Unable to determine status

This script monitors:
- Latest backup age and size
- Backup service status (systemd timer)
- Disk space usage
- GitLab container health
- Recent backup logs for errors

EOF
    exit 0
}

# Handle command line arguments
case "${1:-}" in
    --help|-h)
        usage
        ;;
    *)
        main "$@"
        ;;
esac
