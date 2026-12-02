#!/bin/sh
# The image's /etc/resolv.conf is a symlink to NetworkManager's file in /run,
# which has to exist before anything reads it. (A bind mount does not work:
# NetworkManager replaces the file, and the mount keeps showing the old one.)
# The mount below only serves a system where resolv.conf is a regular file.

[ -n "$IS_CONTAINER" ] && return 0

mkdir -p /run/NetworkManager
touch /run/NetworkManager/resolv.conf

if [ ! -L /etc/resolv.conf ]; then
    if ! mount -o bind /run/NetworkManager/resolv.conf /etc/resolv.conf; then
        msg_warn "Could not make /etc/resolv.conf writable"
    fi
fi
