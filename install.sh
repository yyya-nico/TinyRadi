#!/bin/sh
# Installs build/TinyRadi.app over SSH on a jailbroken device and launches it.
# usage: ./install.sh <ssh arguments>   e.g. ./install.sh -p 2222 root@127.0.0.1
set -eu
cd "$(dirname "$0")/build"
COPYFILE_DISABLE=1 tar --no-xattrs -cf - TinyRadi.app | ssh "$@" '
    set -e
    killall TinyRadi 2>/dev/null || true
    rm -rf /Applications/TinyRadi.app
    tar -xf - -C /Applications/
    chown -R root:wheel /Applications/TinyRadi.app
    su mobile -c uicache
    su mobile -c "uiopen tinyradi://"'
