#!/bin/bash

#===============================================================================
# GitLab Backup Solution Test Suite
# Tests installation, configuration, and basic functionality
#===============================================================================

set -euo pipefail

# Colors
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly RED='\033[0;31m'
readonly BLUE='\033[0;34m'
readonly NC='\033[0m'

# Test results
TESTS_PASSED=0
TESTS_FAILED=0
TESTS_SKIPPED=0

#===============================================================================
# Test Functions
#===============================================================================

test_passed() {
    local test_name="$1"
    echo -e "${GREEN}✓${NC} ${test_name}"
    ((TESTS_PASSED++))
}

test_failed() {
    local test_name="$1"
    local reason="${2:-Unknown}"
    echo -e "${RED}✗${NC} ${test_name}: ${reason}"
    ((TESTS_FAILED++))
}

test_skipped() {
    local test_name="$1"
    local reason="${2:-Not applicable}"
    echo -e "${YELLOW}⊘${NC} ${test_name}: ${reason}"
    ((TESTS_SKIPPED++))
}

#===============================================================================
# Dependency Tests
#===============================================================================

test_dependencies() {
    echo -e "${BLUE}Testing Dependencies...${NC}"

    # Test required commands
    local required_commands=("bash" "docker" "jq" "tar" "gzip" "sha256sum" "sendmail" "bc")

    for cmd in "${required_commands[@]}"; do
        if command -v "${cmd}" &>/dev/null; then
            test_passed "Command available: ${cmd}"
        else
            test_failed "Command missing: ${cmd}" "Install with: apt-get install ${cmd}"
        fi
    done
}

#===============================================================================
# Permission Tests
#===============================================================================

test_permissions() {
    echo ""
    echo -e "${BLUE}Testing Permissions...${NC}"

    # Check docker group
    if groups | grep -q docker; then
        test_passed "User in docker group"
    else
        test_failed "User not in docker group" "Run: sudo usermod -aG docker \$USER"
    fi

    # Check docker access
    if docker ps &>/dev/null; then
        test_passed "Docker daemon accessible"
    else
        test_failed "Cannot access Docker" "Check Docker service status"
    fi

    # Check sudo access
    if sudo -n true 2>/dev/null; then
        test_passed "Passwordless sudo available"
    elif sudo true 2>/dev/null; then
        test_passed "Sudo available (may require password)"
    else
        test_failed "Sudo not available" "User needs sudo access"
    fi
}

#===============================================================================
# File Structure Tests
#===============================================================================

test_file_structure() {
    echo ""
    echo -e "${BLUE}Testing File Structure...${NC}"

    # Check for required files
    local required_files=(
        "lib/common.sh"
        "backup.env"
        "gitlab-backup.sh"
        "gitlab-recovery.sh"
        "verify-backup.sh"
        "backup-monitor.sh"
        "notify-failure.sh"
        "install.sh"
        "README.md"
    )

    for file in "${required_files[@]}"; do
        if [[ -f "${file}" ]]; then
            test_passed "File exists: ${file}"

            # Check if scripts are executable
            if [[ "${file}" == *.sh ]]; then
                if [[ -x "${file}" ]]; then
                    test_passed "File executable: ${file}"
                else
                    test_failed "File not executable: ${file}" "Run: chmod +x ${file}"
                fi
            fi
        else
            test_failed "File missing: ${file}" "File not found in current directory"
        fi
    done
}

#===============================================================================
# Configuration Tests
#===============================================================================

test_configuration() {
    echo ""
    echo -e "${BLUE}Testing Configuration...${NC}"

    if [[ ! -f "backup.env" ]]; then
        test_failed "Configuration file missing" "backup.env not found"
        return
    fi

    # Source the configuration
    # shellcheck disable=SC1091
    source backup.env 2>/dev/null || {
        test_failed "Configuration load failed" "Syntax error in backup.env"
        return
    }

    # Check critical variables
    local critical_vars=(
        "GITLAB_BACKUP_DIR"
        "BACKUP_STORAGE_ROOT"
        "GITLAB_CONTAINER_NAME"
        "RETENTION_DAYS"
    )

    for var in "${critical_vars[@]}"; do
        if [[ -n "${!var:-}" ]]; then
            test_passed "Variable set: ${var}=${!var}"
        else
            test_failed "Variable not set: ${var}" "Set in backup.env"
        fi
    done

    # Check email configuration
    if [[ "${MAIL_ENABLED:-false}" == "true" ]]; then
        if [[ -n "${MAIL_TO:-}" ]]; then
            test_passed "Email configuration: MAIL_TO set"
        else
            test_failed "Email configuration incomplete" "MAIL_TO not set"
        fi
    else
        test_skipped "Email notifications disabled"
    fi
}

#===============================================================================
# Common Library Tests
#===============================================================================

test_common_library() {
    echo ""
    echo -e "${BLUE}Testing Common Library...${NC}"

    if [[ ! -f "lib/common.sh" ]]; then
        test_failed "Common library missing" "lib/common.sh not found"
        return
    fi

    # Try to source the library
    # shellcheck disable=SC1091
    source lib/common.sh 2>/dev/null && {
        test_passed "Common library loadable"
    } || {
        test_failed "Common library syntax error" "Check lib/common.sh"
        return
    }

    # Check for key functions
    local required_functions=(
        "log_info"
        "log_error"
        "send_email_alert"
        "is_gitlab_running"
        "acquire_lock"
        "verify_backup_integrity"
    )

    for func in "${required_functions[@]}"; do
        if declare -f "${func}" &>/dev/null; then
            test_passed "Function available: ${func}"
        else
            test_failed "Function missing: ${func}" "Check lib/common.sh"
        fi
    done
}

#===============================================================================
# GitLab Container Tests
#===============================================================================

test_gitlab_container() {
    echo ""
    echo -e "${BLUE}Testing GitLab Container...${NC}"

    # Check if GitLab container exists
    if docker ps -a --format '{{.Names}}' | grep -q "gitlab"; then
        test_passed "GitLab container exists"

        # Check if running
        if docker ps --format '{{.Names}}' | grep -q "gitlab"; then
            test_passed "GitLab container is running"

            # Try to execute a simple command
            if docker exec gitlab echo "test" &>/dev/null; then
                test_passed "Can execute commands in GitLab container"
            else
                test_failed "Cannot execute commands in container" "Check container status"
            fi
        else
            test_skipped "GitLab container not running" "Start container for full tests"
        fi
    else
        test_failed "GitLab container not found" "Install GitLab CE in Docker"
    fi
}

#===============================================================================
# Installation Tests
#===============================================================================

test_installation() {
    echo ""
    echo -e "${BLUE}Testing Installation...${NC}"

    # Check if installed to /opt/gitlab-backup
    if [[ -d "/opt/gitlab-backup" ]]; then
        test_passed "Installation directory exists: /opt/gitlab-backup"

        # Check for common library
        if [[ -f "/opt/gitlab-backup/lib/common.sh" ]]; then
            test_passed "Common library installed"
        else
            test_failed "Common library not installed" "Run install.sh"
        fi

        # Check for scripts
        if [[ -f "/opt/gitlab-backup/gitlab-backup.sh" ]]; then
            test_passed "Backup script installed"
        else
            test_failed "Backup script not installed" "Run install.sh"
        fi

        # Check for configuration
        if [[ -f "/opt/gitlab-backup/backup.env" ]]; then
            test_passed "Configuration installed"
        else
            test_failed "Configuration not installed" "Run install.sh"
        fi
    else
        test_skipped "Not yet installed" "Run install.sh"
    fi

    # Check backup storage
    if [[ -d "/backup/gitlab" ]]; then
        test_passed "Backup storage directory exists"

        # Check ownership
        local owner=$(stat -c '%U' /backup/gitlab)
        if [[ "${owner}" == "$(whoami)" ]]; then
            test_passed "Backup storage owned by current user"
        else
            test_failed "Backup storage ownership incorrect" "Owner: ${owner}, Expected: $(whoami)"
        fi
    else
        test_skipped "Backup storage not created" "Run install.sh"
    fi

    # Check systemd services
    if systemctl list-unit-files | grep -q "gitlab-backup.timer"; then
        test_passed "Systemd timer installed"

        if systemctl is-enabled gitlab-backup.timer &>/dev/null; then
            test_passed "Systemd timer enabled"
        else
            test_failed "Systemd timer not enabled" "Run: systemctl enable gitlab-backup.timer"
        fi

        if systemctl is-active gitlab-backup.timer &>/dev/null; then
            test_passed "Systemd timer active"
        else
            test_failed "Systemd timer not active" "Run: systemctl start gitlab-backup.timer"
        fi
    else
        test_skipped "Systemd services not installed" "Run install.sh"
    fi
}

#===============================================================================
# Syntax Tests
#===============================================================================

test_syntax() {
    echo ""
    echo -e "${BLUE}Testing Script Syntax...${NC}"

    local scripts=(
        "lib/common.sh"
        "gitlab-backup.sh"
        "gitlab-recovery.sh"
        "verify-backup.sh"
        "backup-monitor.sh"
        "notify-failure.sh"
        "install.sh"
    )

    for script in "${scripts[@]}"; do
        if [[ -f "${script}" ]]; then
            if bash -n "${script}" 2>/dev/null; then
                test_passed "Syntax valid: ${script}"
            else
                test_failed "Syntax error: ${script}" "Run: bash -n ${script}"
            fi
        fi
    done
}

#===============================================================================
# Main Test Runner
#===============================================================================

main() {
    echo -e "${GREEN}========================================${NC}"
    echo -e "${GREEN}GitLab Backup Solution Test Suite${NC}"
    echo -e "${GREEN}========================================${NC}"
    echo ""

    # Run all test suites
    test_dependencies
    test_permissions
    test_file_structure
    test_configuration
    test_common_library
    test_syntax
    test_gitlab_container
    test_installation

    # Summary
    echo ""
    echo -e "${BLUE}========================================${NC}"
    echo -e "${BLUE}Test Summary${NC}"
    echo -e "${BLUE}========================================${NC}"
    echo -e "${GREEN}Passed:  ${TESTS_PASSED}${NC}"
    echo -e "${RED}Failed:  ${TESTS_FAILED}${NC}"
    echo -e "${YELLOW}Skipped: ${TESTS_SKIPPED}${NC}"
    echo ""

    local total=$((TESTS_PASSED + TESTS_FAILED + TESTS_SKIPPED))
    local pass_rate=0
    if [[ ${total} -gt 0 ]]; then
        pass_rate=$(( TESTS_PASSED * 100 / total ))
    fi

    echo "Pass Rate: ${pass_rate}%"
    echo ""

    if [[ ${TESTS_FAILED} -eq 0 ]]; then
        echo -e "${GREEN}✓ All tests passed!${NC}"
        echo ""
        echo "Next steps:"
        echo "  1. Run install.sh if not yet installed"
        echo "  2. Configure backup.env"
        echo "  3. Test backup: /opt/gitlab-backup/gitlab-backup.sh"
        echo "  4. Test recovery: DRY_RUN=true /opt/gitlab-backup/gitlab-recovery.sh"
        exit 0
    else
        echo -e "${RED}✗ Some tests failed${NC}"
        echo ""
        echo "Fix the failed tests before proceeding with installation."
        exit 1
    fi
}

# Display usage
usage() {
    cat <<EOF
Usage: $0

Runs comprehensive tests to verify:
- Dependencies are installed
- Permissions are correct
- File structure is complete
- Configuration is valid
- Scripts have correct syntax
- GitLab container is accessible
- Installation is complete (if already installed)

No arguments required. Simply run:
  ./test-suite.sh

EOF
    exit 0
}

# Check for help flag
if [[ "${1:-}" == "--help" ]] || [[ "${1:-}" == "-h" ]]; then
    usage
fi

# Run tests
main
