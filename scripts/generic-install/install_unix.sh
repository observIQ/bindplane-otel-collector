#!/bin/sh
# Copyright observIQ, Inc.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

set -e

# Constants
DISTRIBUTION=""
REPOSITORY_URL=""
PREREQS="curl printf sed"

usage() {
    echo "Usage: $0 [options]"
    echo ""
    echo "Required arguments:"
    echo "  -d, --distribution NAME  Name of the distribution to install"
    echo ""
    echo "Optional arguments:"
    echo "  -f, --file PATH         Path to local package file (if provided, --version and --url are ignored)"
    echo "  -u, --url URL           GitHub repository URL (e.g., 'https://github.com/org/repo')"
    echo "  -v, --version VERSION   Specify version to install (default: latest)"
    echo "  -e, --endpoint URL      OpAMP endpoint (default: ws://localhost:3001/v1/opamp)"
    echo "  -s, --secret-key KEY    OpAMP secret key"
    echo "  -l, --labels LABELS     Comma-separated list of labels (e.g., 'env=prod,region=us-west')"
    echo "  -r, --uninstall         Uninstall the package"
    echo "  -h, --help              Show this help message"
    exit 1
}

manage_service() {
    echo "Managing service state..."
    if ! command -v systemctl >/dev/null; then
        echo "Warning: systemd not found, service not enabled"
        echo "You will need to manually start the process"
        return
    fi

    # Reload systemd to pick up any changes
    systemctl daemon-reload

    # Check if service is already enabled
    if ! systemctl is-enabled "$DISTRIBUTION" >/dev/null 2>&1; then
        echo "Enabling $DISTRIBUTION service..."
        systemctl enable "$DISTRIBUTION"
    fi

    # Check if service is already running
    if systemctl is-active "$DISTRIBUTION" >/dev/null 2>&1; then
        echo "Restarting $DISTRIBUTION service..."
        systemctl restart "$DISTRIBUTION"
    else
        echo "Starting $DISTRIBUTION service..."
        systemctl start "$DISTRIBUTION"
    fi

    # Verify service status
    if systemctl is-active "$DISTRIBUTION" >/dev/null 2>&1; then
        echo "Service is running"
    else
        echo "Warning: Service failed to start. Check status with: systemctl status $DISTRIBUTION"
        exit 1
    fi
}

create_supervisor_config() {
    echo "Creating supervisor config..."
    if [ -z "$OPAMP_ENDPOINT" ]; then
        OPAMP_ENDPOINT="ws://localhost:3001/v1/opamp"
        echo "No OpAMP endpoint specified, using default: $OPAMP_ENDPOINT"
    fi

    # Create empty file and set permissions before writing sensitive data
    command printf '' >"$SUPERVISOR_YML_PATH"
    chown "$DISTRIBUTION:$DISTRIBUTION" "$SUPERVISOR_YML_PATH"
    chmod 0600 "$SUPERVISOR_YML_PATH"

    # Write configuration line by line
    command printf 'server:\n' >"$SUPERVISOR_YML_PATH"
    command printf '  endpoint: "%s"\n' "$OPAMP_ENDPOINT" >>"$SUPERVISOR_YML_PATH"

    if [ -n "$OPAMP_SECRET_KEY" ]; then
        command printf '  headers:\n' >>"$SUPERVISOR_YML_PATH"
        command printf '    Authorization: "Secret-Key %s"\n' "$OPAMP_SECRET_KEY" >>"$SUPERVISOR_YML_PATH"
    fi

    command printf '  tls:\n' >>"$SUPERVISOR_YML_PATH"
    command printf '    insecure: true\n' >>"$SUPERVISOR_YML_PATH"
    command printf '    insecure_skip_verify: true\n' >>"$SUPERVISOR_YML_PATH"
    command printf 'capabilities:\n' >>"$SUPERVISOR_YML_PATH"
    command printf '  accepts_remote_config: true\n' >>"$SUPERVISOR_YML_PATH"
    command printf '  reports_remote_config: true\n' >>"$SUPERVISOR_YML_PATH"
    command printf '  reports_available_components: true\n' >>"$SUPERVISOR_YML_PATH"
    command printf 'agent:\n' >>"$SUPERVISOR_YML_PATH"
    command printf '  executable: "%s"\n' "$INSTALL_DIR/$DISTRIBUTION" >>"$SUPERVISOR_YML_PATH"
    command printf '  config_apply_timeout: 30s\n' >>"$SUPERVISOR_YML_PATH"
    command printf '  bootstrap_timeout: 5s\n' >>"$SUPERVISOR_YML_PATH"

    if [ -n "$OPAMP_LABELS" ]; then
        command printf '  description:\n' >>"$SUPERVISOR_YML_PATH"
        command printf '    non_identifying_attributes:\n' >>"$SUPERVISOR_YML_PATH"
        command printf '      service.labels: "%s"\n' "$OPAMP_LABELS" >>"$SUPERVISOR_YML_PATH"
    fi

    command printf 'storage:\n' >>"$SUPERVISOR_YML_PATH"
    command printf '  directory: "%s"\n' "$INSTALL_DIR/supervisor_storage" >>"$SUPERVISOR_YML_PATH"
    command printf 'telemetry:\n' >>"$SUPERVISOR_YML_PATH"
    command printf '  logs:\n' >>"$SUPERVISOR_YML_PATH"
    command printf '    level: 0\n' >>"$SUPERVISOR_YML_PATH"
    command printf '    output_paths: ["%s"]\n' "$INSTALL_DIR/supervisor.log" >>"$SUPERVISOR_YML_PATH"
}

set_os_arch() {
    os_arch=$(uname -m)
    case "$os_arch" in
    # arm64 strings. These are from https://stackoverflow.com/questions/45125516/possible-values-for-uname-m
    aarch64 | arm64 | aarch64_be | armv8b | armv8l)
        os_arch="arm64"
        ;;
    x86_64)
        os_arch="amd64"
        ;;
    # experimental PowerPC arch support for collector
    ppc64)
        os_arch="ppc64"
        ;;
    ppc64le)
        os_arch="ppc64le"
        ;;
    s390x)
        os_arch="s390x"
        ;;
    # armv6/32bit. These are what raspberry pi can return, which is the main reason we support 32-bit arm
    arm | armv6l | armv7l)
        os_arch="arm"
        ;;
    *)
        echo "Unsupported os arch: $os_arch"
        exit 1
        ;;
    esac
}

# latest_version gets the tag of the latest release, without the v prefix.
latest_version() {
    lv=$(curl -Ls -o /dev/null -w '%{url_effective}' "$repository_url/releases/latest")
    lv=${lv##*/} # Remove everything before the last '/'
    lv=${lv#v}   # Remove the 'v' prefix if it exists
    echo "$lv"
}

verify_version() {
    if [ -z "$version" ]; then
        version=$(latest_version)
    fi
}

# install_tarball extracts a distribution tarball into $INSTALL_DIR and records its
# files, so uninstall removes exactly those.
install_tarball() {
    tar tzf "$1" >"$INSTALL_DIR/.install-files" || return 1
    tar xzf "$1" -C "$INSTALL_DIR"
}

# remove_install_dir removes the files install_tarball recorded and the files this
# script writes, then the directory once it's empty. It never deletes the whole
# directory, since that may hold files this script didn't install.
remove_install_dir() {
    [ -d "$INSTALL_DIR" ] || return 0
    if [ -f "$INSTALL_DIR/.install-files" ]; then
        # Deepest paths first, so each directory is empty when it's reached
        LC_ALL=C sort -r "$INSTALL_DIR/.install-files" | while IFS= read -r _path; do
            _path=${_path#./}
            _path=${_path%/}
            case "$_path" in
                /*) continue ;;
            esac
            case "/$_path/" in
                // | */../* | */./*) continue ;;
            esac
            if [ -d "$INSTALL_DIR/$_path" ] && [ ! -L "$INSTALL_DIR/$_path" ]; then
                rmdir "$INSTALL_DIR/$_path" 2>/dev/null || true
            else
                rm -f "$INSTALL_DIR/$_path"
            fi
        done
    fi
    rm -f "$INSTALL_DIR/.install-files" "$INSTALL_DIR/supervisor_config.yaml" "$INSTALL_DIR/supervisor.log"
    rm -rf "$INSTALL_DIR/supervisor_storage"
    if ! rmdir "$INSTALL_DIR" 2>/dev/null; then
        echo "Left $INSTALL_DIR in place, since it holds files this script didn't install"
    fi
}

download_and_install() {
    if [ -n "$local_file" ]; then
        echo "Installing from local file: $local_file"

        case "$pkg_type" in
        tar.gz)
            mkdir -p "$INSTALL_DIR"
            install_tarball "$local_file"
            ;;
        deb)
            dpkg -i "$local_file"
            ;;
        rpm)
            rpm -U "$local_file"
            ;;
        esac
    else
        verify_version
        set_os_arch
        download_and_install_url="${repository_url}/releases/download/v${version}/${DISTRIBUTION}_v${version}_linux_${os_arch}.${pkg_type}"
        echo "Downloading: $download_and_install_url"

        case "$pkg_type" in
        tar.gz)
            mkdir -p "$INSTALL_DIR"
            tar_tmp_file="/tmp/${DISTRIBUTION}_${version}.tar.gz"
            curl -L "$download_and_install_url" -o "$tar_tmp_file"
            install_tarball "$tar_tmp_file"
            rm -f "$tar_tmp_file"
            ;;
        deb)
            deb_tmp_file="/tmp/${DISTRIBUTION}_${version}.deb"
            curl -L "$download_and_install_url" -o "$deb_tmp_file"
            dpkg -i "$deb_tmp_file"
            rm -f "$deb_tmp_file"
            ;;
        rpm)
            rpm_tmp_file="/tmp/${DISTRIBUTION}_${version}.rpm"
            curl -L "$download_and_install_url" -o "$rpm_tmp_file"
            rpm -U "$rpm_tmp_file"
            rm -f "$rpm_tmp_file"
            ;;
        esac
    fi
}

# detect_distro_package_type prints the native package type ("deb" or "rpm") for
# this system. It uses a multi-layer fallback chain so that the presence of a
# cross-packaging tool (e.g. dpkg installed on Fedora) does not cause a wrong result.
#
# Fallback order:
#   1. /etc/os-release ID and ID_LIKE  (RHEL 7+, SLES 12+, all modern distros)
#   2. Distro-specific files           (RHEL 5, SLES 11, older CentOS/Fedora)
#   3. High-level package managers     (apt-get, dnf, yum, zypper)
#   4. Low-level packaging tools       (dpkg, rpm — least reliable)
#
# Prints nothing and returns 1 if detection fails.
detect_distro_package_type() {
    # 1. /etc/os-release — most reliable on modern systems
    if [ -f /etc/os-release ]; then
        _os_id=$(. /etc/os-release && echo "$ID")
        _os_id_like=$(. /etc/os-release && echo "${ID_LIKE:-}")

        _os_ids="$_os_id $_os_id_like"
        case "$_os_ids" in
            *debian*|*ubuntu*|*raspbian*|*linuxmint*)
                echo "deb"
                return 0
                ;;
            *rhel*|*centos*|*fedora*|*rocky*|*almalinux*|*amzn*|*sles*|*suse*|*opensuse*)
                echo "rpm"
                return 0
                ;;
        esac
    fi

    # 2. Distro-specific files (covers RHEL 5, SLES 11 SP4, and similar legacy systems)
    if [ -f /etc/debian_version ]; then
        echo "deb"
        return 0
    fi

    if [ -f /etc/redhat-release ] || [ -f /etc/centos-release ] || [ -f /etc/fedora-release ]; then
        echo "rpm"
        return 0
    fi

    if [ -f /etc/SuSE-release ]; then
        echo "rpm"
        return 0
    fi

    # 3. High-level package managers (stronger signal than the low-level tools)
    if command -v apt-get >/dev/null 2>&1; then
        echo "deb"
        return 0
    fi

    if command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1 || command -v zypper >/dev/null 2>&1; then
        echo "rpm"
        return 0
    fi

    # 4. Last resort: low-level tools. These are the least reliable because
    # cross-packaging tools (e.g. dpkg on an RPM system) can cause false positives.
    if command -v dpkg >/dev/null 2>&1; then
        echo "deb"
        return 0
    fi

    if command -v rpm >/dev/null 2>&1; then
        echo "rpm"
        return 0
    fi

    return 1
}

detect_package_type() {
    pkg_type=$(detect_distro_package_type) || pkg_type="tar.gz"
    echo "Auto-detected package type: $pkg_type"
}

dependencies_check() {
    FAILED_PREREQS=''
    for prerequisite in $PREREQS; do
        if command -v "$prerequisite" >/dev/null; then
            continue
        else
            if [ -z "$FAILED_PREREQS" ]; then
                FAILED_PREREQS="$prerequisite"
            else
                FAILED_PREREQS="$FAILED_PREREQS, $prerequisite"
            fi
        fi
    done

    if [ -n "$FAILED_PREREQS" ]; then
        echo "The following dependencies are required by this script: [$FAILED_PREREQS]"
        exit 1
    fi
}

install() {
    dependencies_check
    detect_package_type
    download_and_install
    create_supervisor_config
    manage_service

    echo "Installation complete!"
    echo "Installation directory: $INSTALL_DIR"
    echo "Supervisor config: $SUPERVISOR_YML_PATH"
}

uninstall() {
    echo "Uninstalling $DISTRIBUTION..."
    if command -v systemctl >/dev/null; then
        systemctl stop "$DISTRIBUTION" >/dev/null 2>&1 || true
        systemctl disable "$DISTRIBUTION" >/dev/null 2>&1 || true
    fi

    # Remove package if it was installed via package manager
    _uninstall_pkg_type=$(detect_distro_package_type) || true
    case "$_uninstall_pkg_type" in
        deb) dpkg -r "$DISTRIBUTION" >/dev/null 2>&1 || true ;;
        rpm) rpm -e "$DISTRIBUTION" >/dev/null 2>&1 || true ;;
    esac

    remove_install_dir
    echo "Uninstallation complete"
}

verify_distribution() {
    # Check if distribution is provided
    if [ -z "$DISTRIBUTION" ]; then
        echo "Error: Distribution name is required"
        echo "   1. Use the -d/--distribution option"
        echo "   2. Set the DISTRIBUTION constant in the script"
        usage
    fi

    case "$DISTRIBUTION" in
        # The characters are listed explicitly because bracket ranges such as A-Z
        # depend on the locale.
        . | .. | -* | *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-]*)
            echo "Error: Distribution name can only contain letters, digits, '.', '_' and '-'"
            exit 1
            ;;
    esac

    # Set constants dependent on distribution name
    INSTALL_DIR="/opt/$DISTRIBUTION"
    SUPERVISOR_YML_PATH="$INSTALL_DIR/supervisor_config.yaml"
}

get_repository_url() {
    if [ -n "$url" ]; then
        repository_url="$url"
    elif [ -n "$REPOSITORY_URL" ]; then
        repository_url="$REPOSITORY_URL"
    else
        echo "Error: No repository URL specified. Please either:"
        echo "  1. Use the -b/--base-url option"
        echo "  2. Set the REPOSITORY_URL constant in the script"
        exit 1
    fi
    echo "Using repository URL: $repository_url"
}

parse_args() {
    # Set default version
    version=""
    local_file=""

    while [ -n "$1" ]; do
        case "$1" in
        -d | --distribution)
            DISTRIBUTION=$2
            shift 2
            ;;
        -f | --file)
            local_file=$2
            if [ ! -f "$local_file" ]; then
                echo "Error: File not found: $local_file"
                exit 1
            fi
            shift 2
            ;;
        -u | --url)
            url=$2
            shift 2
            ;;
        -v | --version)
            version=$2
            shift 2
            ;;
        -e | --endpoint)
            OPAMP_ENDPOINT=$2
            shift 2
            ;;
        -s | --secret-key)
            OPAMP_SECRET_KEY=$2
            shift 2
            ;;
        -l | --labels)
            OPAMP_LABELS=$2
            shift 2
            ;;
        -r | --uninstall)
            verify_distribution
            uninstall
            exit 0
            ;;
        -h | --help)
            usage
            ;;
        *)
            echo "Invalid argument: $1"
            usage
            ;;
        esac
    done

    verify_distribution

    # Only get repository URL if we're not using a local file
    if [ -z "$local_file" ]; then
        get_repository_url
    fi
}

check_root() {
    if [ "$(id -u)" != "0" ]; then
        echo "This script must be run as root or using sudo"
        exit 1
    fi
}

main() {
    check_root
    parse_args "$@"
    install
}

main "$@"
