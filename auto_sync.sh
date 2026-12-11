#!/bin/bash

echo "Starting AUR sync at $(date)"

# Lowest CPU priority: full speed when the node is idle, other pods first when it is busy
renice -n 19 -p $$ >/dev/null

sudo pacman --noconfirm -Sy

MAX_ATTEMPTS=5
failed=()

sync_with_retry() {
    local name="$1"
    local logfile="$2"
    shift 2

    local attempt=1
    while [ $attempt -le $MAX_ATTEMPTS ]; do
        echo "$name attempt $attempt/$MAX_ATTEMPTS"
        set +e
        "$@" 2>&1 | tee "$logfile"
        local exit_code=${PIPESTATUS[0]}
        set -e

        if [ $exit_code -eq 0 ]; then
            echo "$name successful!"
            return 0
        fi

        echo "$name failed with exit code $exit_code"

        if grep -q "unknown public key" "$logfile"; then
            echo "Importing missing GPG keys..."
            grep "unknown public key" "$logfile" | sed -n 's/.*unknown public key \([A-F0-9]*\).*/\1/p' | sort -u | while read -r key; do
                echo "Importing key: $key"
                gpg --keyserver keyserver.ubuntu.com --recv-keys "$key" || gpg --keyserver keys.openpgp.org --recv-keys "$key" || echo "Failed to import $key"
            done
        fi

        attempt=$((attempt + 1))
        if [ $attempt -le $MAX_ATTEMPTS ]; then
            echo "Retrying in 5 seconds..."
            sleep 5
        else
            echo "$name failed after $MAX_ATTEMPTS attempts"
            return 1
        fi
    done
}

build_vcs() {
    local pkg=$1 old=$2 new
    cd /tmp && aur fetch "$pkg" && cd "$pkg" || return 1
    # Patch zfs-utils-git: upstream no longer installs sudoers.d with --with-config=user
    if [ "$pkg" = 'zfs-utils-git' ]; then
        sed -i 's|chmod 750 ${pkgdir}/etc/sudoers.d|[ -d ${pkgdir}/etc/sudoers.d ] \&\& chmod 750 ${pkgdir}/etc/sudoers.d|' PKGBUILD
        sed -i 's|chmod 440 ${pkgdir}/etc/sudoers.d/zfs|[ -f ${pkgdir}/etc/sudoers.d/zfs ] \&\& chmod 440 ${pkgdir}/etc/sudoers.d/zfs|' PKGBUILD
    fi
    # Patch llama.cpp-vulkan-git: PKGBUILD misses shaderc (glslc) makedep; build portable CPU code, not -march=native of the k8s node
    if [ "$pkg" = 'llama.cpp-vulkan-git' ]; then
        sed -i 's/^makedepends=(/makedepends=(shaderc /' PKGBUILD
        export _llamacpp_build_universal=true
    fi
    # Upstream unchanged: keep the built package (aur srcver fetches the sources and runs pkgver())
    new=$(aur srcver . | awk '{print $2; exit}')
    if [ -n "$new" ] && [ -n "$old" ] && [ "$(vercmp "$new" "$old")" -le 0 ]; then
        echo "$pkg $old is up to date"
        return 0
    fi
    aur build --no-confirm --database=aur --syncdeps --force --margs --noconfirm,--cleanbuild
}

echo "Updating VCS packages..."
vcs_pkgs=$(pacman -Sl aur 2>/dev/null | awk '{print $2}' | grep -E -- '-(git|svn|hg|bzr)$' || true)
if [ -n "$vcs_pkgs" ]; then
    for pkg in $vcs_pkgs; do
        # zfs-dkms-git and zfs-utils-git need the same version
        if [[ $pkg == zfs-* && " ${failed[*]}" == *" zfs-"* ]]; then
            echo "Skipping $pkg: another ZFS package failed"
            continue
        fi
        echo "Processing VCS package: $pkg"
        old=$(pacman -Sl aur | awk -v p="$pkg" '$2 == p {print $3}')
        sync_with_retry "VCS sync $pkg" /tmp/aur-sync-vcs.log build_vcs "$pkg" "$old" || failed+=("$pkg")
    done
else
    echo "No VCS packages found"
fi

echo "Updating all packages in repository..."
# ninja mode with --keep-going 0: a package that fails doesn't stop the others
export AUR_SYNC_USE_NINJA=1
sync_with_retry "Sync" /tmp/aur-sync.log aur sync --no-view --no-confirm --keep-going 0 --database=aur -u || failed+=("sync")

echo "Sync completed at $(date)"

if [ ${#failed[@]} -gt 0 ]; then
    echo "Failed: ${failed[*]}"
    exit 1
fi
