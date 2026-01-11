#!/bin/bash
#
# VirtualHere USB Server Upgrade Script
# Automatically detects, backs up, and upgrades specialized VirtualHere builds
#
# Usage: sudo ./virtualhere-upgrade.sh [--check-only]
#
# https://github.com/pacepace/virtualhere-upgrade
#

set -euo pipefail

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color

# Configuration
DOWNLOAD_BASE="https://www.virtualhere.com/sites/default/files/usbserver"
BACKUP_DIR="/usr/local/sbin/virtualhere-backups"
SERVICE_NAME="virtualhere"
SCRIPT_NAME=$(basename "$0")

# Global state tracking
TEMP_BINARY=""
BACKUP_FILE=""
CURRENT_BINARY=""
BINARY_NAME=""
CURRENT_VERSION=""
NEW_VERSION=""
RUNNING_VERSION=""
DOWNLOAD_URL=""
REMOTE_LENGTH=""
POSSIBLY_CURRENT=false
SERVICE_WAS_RUNNING=false
UPGRADE_IN_PROGRESS=false

log_info()  { echo -e "${CYAN}[INFO]${NC} $1"; }
log_ok()    { echo -e "${GREEN}[OK]${NC} $1"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }

# Cleanup function called on exit
cleanup() {
    local exit_code=$?
    
    # Remove temp file if it exists
    if [[ -n "$TEMP_BINARY" && -f "$TEMP_BINARY" ]]; then
        rm -f "$TEMP_BINARY"
    fi
    
    # If we were mid-upgrade and something failed, try to recover
    if [[ "$UPGRADE_IN_PROGRESS" == true && $exit_code -ne 0 ]]; then
        log_error "Script interrupted during upgrade!"
        rollback
    fi
    
    exit $exit_code
}

# Set trap for cleanup on any exit
trap cleanup EXIT INT TERM

# Check for root
check_root() {
    if [[ $EUID -ne 0 ]]; then
        log_error "This script must be run as root (use sudo)"
        exit 1
    fi
}

# Check if another instance of this script is already running
check_already_running() {
    local my_pid=$$
    local other_pids
    
    # Find other processes running this script (exclude our PID)
    other_pids=$(pgrep -f "$SCRIPT_NAME" 2>/dev/null | grep -v "^${my_pid}$" || true)
    
    if [[ -n "$other_pids" ]]; then
        for pid in $other_pids; do
            if [[ -d "/proc/$pid" ]]; then
                local cmdline
                cmdline=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)
                if [[ "$cmdline" == *"$SCRIPT_NAME"* && "$cmdline" == *"bash"* ]]; then
                    log_error "Another instance of this script is already running (PID: $pid)"
                    exit 1
                fi
            fi
        done
    fi
}

# Detect running VirtualHere process and extract details
detect_current_install() {
    log_info "Detecting current VirtualHere installation..."
    
    local proc_line
    proc_line=$(ps aux | grep -E 'vhusbd[a-z0-9]+' | grep -v grep | head -1 || true)
    
    if [[ -z "$proc_line" ]]; then
        log_error "No running VirtualHere process found"
        exit 1
    fi
    
    # Extract binary path - look for path containing vhusbd
    CURRENT_BINARY=$(echo "$proc_line" | grep -oE '/[^ ]*vhusbd[a-z0-9]+' | head -1 || true)
    
    if [[ -z "$CURRENT_BINARY" ]]; then
        log_error "Could not parse binary path from process list"
        log_error "Process line was: $proc_line"
        exit 1
    fi
    
    if [[ ! -f "$CURRENT_BINARY" ]]; then
        log_error "Binary not found at detected path: $CURRENT_BINARY"
        exit 1
    fi
    
    BINARY_NAME=$(basename "$CURRENT_BINARY")
    CURRENT_VERSION=$("$CURRENT_BINARY" -h 2>&1 | grep -oP 'v\d+\.\d+\.\d+' | head -1 || echo "unknown")
    
    log_ok "Found: $CURRENT_BINARY"
    log_ok "Version: $CURRENT_VERSION"
    log_ok "Binary name: $BINARY_NAME"
}

# Check remote version via Last-Modified header
check_remote_version() {
    log_info "Checking remote version..."
    
    DOWNLOAD_URL="${DOWNLOAD_BASE}/${BINARY_NAME}"
    
    local headers
    headers=$(curl -sIL --max-time 30 "$DOWNLOAD_URL" 2>/dev/null || true)
    
    if [[ -z "$headers" ]]; then
        log_error "Failed to connect to download server"
        exit 1
    fi
    
    local http_code
    http_code=$(echo "$headers" | grep -i "^HTTP" | tail -1 | awk '{print $2}' || true)
    
    if [[ "$http_code" != "200" ]]; then
        log_error "Failed to reach download URL: $DOWNLOAD_URL (HTTP ${http_code:-empty})"
        exit 1
    fi
    
    local remote_modified
    remote_modified=$(echo "$headers" | grep -i "^Last-Modified:" | tail -1 | cut -d: -f2- | xargs 2>/dev/null || echo "unknown")
    REMOTE_LENGTH=$(echo "$headers" | grep -i "^Content-Length:" | tail -1 | awk '{print $2}' | tr -d '\r' || true)
    
    local local_modified
    local_modified=$(stat -c %y "$CURRENT_BINARY" 2>/dev/null | cut -d. -f1)
    local local_length
    local_length=$(stat -c %s "$CURRENT_BINARY" 2>/dev/null)
    
    log_info "Local:  Modified $local_modified, Size: $local_length bytes"
    if [[ -n "$REMOTE_LENGTH" ]]; then
        log_info "Remote: Modified $remote_modified, Size: $REMOTE_LENGTH bytes"
    else
        log_info "Remote: Modified $remote_modified, Size: unknown (chunked transfer)"
    fi
    
    if [[ -n "$REMOTE_LENGTH" && "$local_length" == "$REMOTE_LENGTH" ]]; then
        log_ok "Binary sizes match - you may already be up to date"
        POSSIBLY_CURRENT=true
    else
        log_warn "Update likely available"
        POSSIBLY_CURRENT=false
    fi
}

# Create backup
create_backup() {
    log_info "Creating backup..."
    
    mkdir -p "$BACKUP_DIR"
    
    BACKUP_FILE="${BACKUP_DIR}/${BINARY_NAME}.$(date +%Y%m%d-%H%M%S).backup"
    
    if ! cp "$CURRENT_BINARY" "$BACKUP_FILE"; then
        log_error "Failed to create backup"
        exit 1
    fi
    
    if [[ ! -f "$BACKUP_FILE" ]]; then
        log_error "Backup file not created"
        exit 1
    fi
    
    log_ok "Backup created: $BACKUP_FILE"
}

# Download new version
download_new_version() {
    log_info "Downloading latest version..."
    
    TEMP_BINARY=$(mktemp)
    
    if ! curl -sL --fail --max-time 120 "$DOWNLOAD_URL" -o "$TEMP_BINARY"; then
        log_error "Download failed"
        exit 1
    fi
    
    if [[ -n "$REMOTE_LENGTH" ]]; then
        local downloaded_size
        downloaded_size=$(stat -c %s "$TEMP_BINARY")
        if [[ "$downloaded_size" != "$REMOTE_LENGTH" ]]; then
            log_error "Download incomplete: expected $REMOTE_LENGTH bytes, got $downloaded_size"
            exit 1
        fi
    fi
    
    if ! file "$TEMP_BINARY" | grep -q "ELF"; then
        log_error "Downloaded file is not a valid ELF binary"
        exit 1
    fi
    
    chmod +x "$TEMP_BINARY"
    
    NEW_VERSION=$("$TEMP_BINARY" -h 2>&1 | grep -oP 'v\d+\.\d+\.\d+' | head -1 || echo "unknown")
    log_ok "Downloaded version: $NEW_VERSION"
    
    if [[ "$NEW_VERSION" == "$CURRENT_VERSION" ]]; then
        log_warn "Downloaded version ($NEW_VERSION) is same as current ($CURRENT_VERSION)"
        read -p "Continue anyway? [y/N] " -n 1 -r
        echo
        if [[ ! $REPLY =~ ^[Yy]$ ]]; then
            log_info "Upgrade cancelled"
            exit 0
        fi
    fi
}

# Stop service
stop_service() {
    log_info "Stopping $SERVICE_NAME service..."
    
    if systemctl is-active --quiet "$SERVICE_NAME"; then
        SERVICE_WAS_RUNNING=true
        
        if ! systemctl stop "$SERVICE_NAME"; then
            log_error "Failed to stop service"
            exit 1
        fi
        
        sleep 2
        
        if systemctl is-active --quiet "$SERVICE_NAME"; then
            log_error "Service did not stop cleanly"
            exit 1
        fi
        
        log_ok "Service stopped"
    else
        SERVICE_WAS_RUNNING=false
        log_warn "Service was not running"
    fi
}

# Install new binary
install_new_binary() {
    log_info "Installing new binary..."
    
    if ! cp "$TEMP_BINARY" "$CURRENT_BINARY"; then
        log_error "Failed to copy new binary"
        return 1
    fi
    
    chmod +x "$CURRENT_BINARY"
    rm -f "$TEMP_BINARY"
    TEMP_BINARY=""
    
    log_ok "Binary installed: $CURRENT_BINARY"
}

# Start service
start_service() {
    log_info "Starting $SERVICE_NAME service..."
    
    if ! systemctl start "$SERVICE_NAME"; then
        log_error "systemctl start failed"
        return 1
    fi
    
    sleep 2
    
    if systemctl is-active --quiet "$SERVICE_NAME"; then
        log_ok "Service started successfully"
    else
        log_error "Service failed to start"
        return 1
    fi
}

# Verify upgrade
verify_upgrade() {
    log_info "Verifying upgrade..."
    
    if ! pgrep -f "$BINARY_NAME" > /dev/null; then
        log_error "Process not running after upgrade"
        return 1
    fi
    
    RUNNING_VERSION=$("$CURRENT_BINARY" -h 2>&1 | grep -oP 'v\d+\.\d+\.\d+' | head -1 || echo "unknown")
    
    log_ok "Running version: $RUNNING_VERSION"
    
    echo ""
    systemctl status "$SERVICE_NAME" --no-pager -l 2>/dev/null | head -15 || true
}

# Rollback function
rollback() {
    log_error "Initiating rollback..."
    
    if [[ -n "$BACKUP_FILE" && -f "$BACKUP_FILE" ]]; then
        log_info "Restoring from backup: $BACKUP_FILE"
        
        if cp "$BACKUP_FILE" "$CURRENT_BINARY"; then
            chmod +x "$CURRENT_BINARY"
            
            if [[ "$SERVICE_WAS_RUNNING" == true ]]; then
                log_info "Restarting service..."
                systemctl start "$SERVICE_NAME" 2>/dev/null || log_error "Failed to restart service after rollback"
            fi
            
            if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
                log_warn "Rolled back to previous version successfully"
            else
                log_error "Rollback completed but service is not running"
            fi
        else
            log_error "Failed to restore backup!"
        fi
    else
        log_error "No backup file available for rollback!"
        if [[ "$SERVICE_WAS_RUNNING" == true ]]; then
            log_info "Attempting to start service with existing binary..."
            systemctl start "$SERVICE_NAME" 2>/dev/null || log_error "Failed to start service"
        fi
    fi
}

# Cleanup old backups (keep last 3)
cleanup_old_backups() {
    log_info "Cleaning up old backups (keeping last 3)..."
    
    if [[ ! -d "$BACKUP_DIR" ]]; then
        return
    fi
    
    local backup_files
    backup_files=$(find "$BACKUP_DIR" -maxdepth 1 -name "*.backup" -type f 2>/dev/null | wc -l)
    
    if [[ "$backup_files" -gt 3 ]]; then
        find "$BACKUP_DIR" -maxdepth 1 -name "*.backup" -type f -printf '%T@ %p\n' 2>/dev/null | \
            sort -n | \
            head -n -3 | \
            cut -d' ' -f2- | \
            while IFS= read -r file; do
                rm -f "$file"
                log_info "Removed old backup: $(basename "$file")"
            done
    fi
}

# Main execution
main() {
    echo ""
    echo "=========================================="
    echo "  VirtualHere USB Server Upgrade Script"
    echo "=========================================="
    echo ""
    
    local check_only=false
    if [[ "${1:-}" == "--check-only" ]]; then
        check_only=true
    fi
    
    check_root
    check_already_running
    detect_current_install
    check_remote_version
    
    if [[ "$check_only" == true ]]; then
        echo ""
        log_info "Check-only mode, exiting."
        exit 0
    fi
    
    if [[ "$POSSIBLY_CURRENT" == true ]]; then
        echo ""
        read -p "Binary sizes match. Continue with upgrade anyway? [y/N] " -n 1 -r
        echo
        if [[ ! $REPLY =~ ^[Yy]$ ]]; then
            log_info "Upgrade cancelled"
            exit 0
        fi
    fi
    
    echo ""
    log_warn "This will upgrade VirtualHere and briefly interrupt USB sharing"
    read -p "Continue with upgrade? [y/N] " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        log_info "Upgrade cancelled"
        exit 0
    fi
    
    echo ""
    create_backup
    download_new_version
    
    UPGRADE_IN_PROGRESS=true
    
    stop_service
    
    if ! install_new_binary; then
        log_error "Install failed"
        rollback
        exit 1
    fi
    
    if ! start_service; then
        rollback
        exit 1
    fi
    
    if ! verify_upgrade; then
        rollback
        exit 1
    fi
    
    UPGRADE_IN_PROGRESS=false
    
    cleanup_old_backups
    
    echo ""
    echo "=========================================="
    log_ok "Upgrade completed successfully!"
    echo "=========================================="
    echo ""
    echo "Previous version: $CURRENT_VERSION"
    echo "New version:      $RUNNING_VERSION"
    echo "Backup location:  $BACKUP_FILE"
    echo ""
}

main "$@"
