#!/bin/sh
set -eu
mkdir -p /rootfs/usr/local/bin /rootfs/usr/local/lib/redis/modules \
    /rootfs/etc/redis /rootfs/data /rootfs/tmp
install -m 0755 src/redis-server src/redis-cli /rootfs/usr/local/bin/
for module in redisbloom/redisbloom redisearch/redisearch redisjson/rejson redistimeseries/redistimeseries; do
    install -m 0755 "modules/${module}.so" /rootfs/usr/local/lib/redis/modules/
done
strip --strip-unneeded /rootfs/usr/local/bin/redis-server /rootfs/usr/local/bin/redis-cli /rootfs/usr/local/lib/redis/modules/*.so

# Identify package owners of the complete ELF dependency closure. Zypper, not
# this script, installs the runtime libraries and their package dependencies.
: > /tmp/runtime-libraries
for binary in /rootfs/usr/local/bin/redis-server /rootfs/usr/local/bin/redis-cli /rootfs/usr/local/lib/redis/modules/*.so; do
    ldd "${binary}" > /tmp/ldd-output
    if grep -q 'not found' /tmp/ldd-output; then
        cat /tmp/ldd-output >&2
        exit 1
    fi
    awk '/=> \/.* \(/ {print $3} /^\s*\/.* \(/ {print $1}' /tmp/ldd-output >> /tmp/runtime-libraries
done
: > /tmp/runtime-package-names
sort -u /tmp/runtime-libraries | while IFS= read -r library; do
    test -f "${library}"
    rpm -qf "$(readlink -f "${library}")" --qf '%{NAME}\n' >> /tmp/runtime-package-names
done
sort -u /tmp/runtime-package-names > /tmp/runtime-package-names.sorted
# Packages that must stay even though nothing in the rootfs requires them:
# the ELF owners, the OS identity, and the base layout (/etc/passwd, /lib64).
{
    printf '%s\n' openSUSE-release filesystem system-user-root
    cat /tmp/runtime-package-names.sorted
} | sort -u > /tmp/protected-packages

# busybox-sh is the smallest /bin/sh provider for package scriptlets during
# installation; it and the rest of the shell are removed below.
set -- openSUSE-release busybox-sh
while IFS= read -r package; do
    set -- "$@" "$package"
done < /tmp/runtime-package-names.sorted
zypper --installroot /rootfs --non-interactive --gpg-auto-import-keys \
    install --no-recommends "$@"
zypper --installroot /rootfs --non-interactive clean --all
rm -rf /rootfs/var/cache/zypp

# Redis never executes a shell. Package scriptlets need /bin/sh and
# /usr/bin/env (libopenssl3 requires it) only while installing, so erase their
# providers without dependency checks, then erase every package nothing else
# requires. Only those install-time requirements remain unsatisfied in the
# RPM database.
rpm --root /rootfs -q --whatprovides /usr/bin/sh /usr/bin/env --qf '%{NAME}\n' |
    sort -u > /tmp/shell-packages
if grep -Fxf /tmp/protected-packages /tmp/shell-packages; then
    echo 'A protected runtime package provides the shell or env' >&2
    exit 1
fi
xargs rpm --root /rootfs -e --nodeps --noscripts --notriggers < /tmp/shell-packages
pruned=1
while [ "$pruned" = 1 ]; do
    pruned=0
    for package in $(rpm --root /rootfs -qa --qf '%{NAME}\n'); do
        if grep -Fqx "$package" /tmp/protected-packages; then
            continue
        fi
        if rpm --root /rootfs -e --test --noscripts "$package" > /dev/null 2>&1; then
            echo "Removing unrequired package ${package}"
            rpm --root /rootfs -e --noscripts --notriggers "$package"
            pruned=1
        fi
    done
done
for path in /usr/bin/sh /usr/bin/bash /usr/bin/busybox /usr/bin/env; do
    if [ -e "/rootfs${path}" ] || [ -L "/rootfs${path}" ]; then
        echo "${path} remains in the runtime rootfs" >&2
        exit 1
    fi
done
rpm --root /rootfs -q openSUSE-release
test -s /rootfs/usr/lib/os-release
mkdir -p /rootfs/usr/share/redis
rpm --root /rootfs -qa --qf '%{NAME} %{VERSION}-%{RELEASE}.%{ARCH}\n' |
    sort > /rootfs/usr/share/redis/runtime-packages.txt

# Check the actual installed loader/library set before starting Redis.
interpreter=$(readelf -l /rootfs/usr/local/bin/redis-server |
    sed -n 's/.*Requesting program interpreter: \([^]]*\)].*/\1/p')
test -n "$interpreter"
chroot /rootfs "$interpreter" --list /usr/local/bin/redis-server
chroot /rootfs "$interpreter" --list /usr/local/bin/redis-cli
for module in /rootfs/usr/local/lib/redis/modules/*.so; do
    chroot /rootfs "$interpreter" --list "${module#/rootfs}"
done
install -m 0644 /opt/build/redis.conf /rootfs/etc/redis/redis.conf
for project in . modules/redisbloom/src modules/redisearch/src modules/redisjson/src modules/redistimeseries/src; do
    case "$project" in .) name=redis ;; *) name=$(basename "$(dirname "$project")") ;; esac
    mkdir -p "/rootfs/usr/share/licenses/${name}"
    for license in "$project"/LICENSE* "$project"/COPYING* "$project"/RSAL* "$project"/SSPL* "$project"/AGPL*; do
        if [ -f "$license" ]; then cp "$license" "/rootfs/usr/share/licenses/${name}/"; fi
    done
done
if awk -F: '$1 == "redis" || $3 == 999 {found=1} END {exit !found}' /rootfs/etc/passwd; then
    echo 'Redis name or uid 999 already exists in runtime rootfs' >&2
    exit 1
fi
if awk -F: '$1 == "redis" || $3 == 999 {found=1} END {exit !found}' /rootfs/etc/group; then
    echo 'Redis group name or gid 999 already exists in runtime rootfs' >&2
    exit 1
fi
printf 'redis:x:999:999:Redis:/data:/sbin/nologin\n' >> /rootfs/etc/passwd
printf 'redis:x:999:\n' >> /rootfs/etc/group
chmod 1777 /rootfs/tmp
chown 999:999 /rootfs/data
find /rootfs -type f -print | sort
