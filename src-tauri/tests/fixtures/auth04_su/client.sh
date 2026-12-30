#!/bin/sh
set -eu

exec ssh -F /dev/null \
    -o BatchMode=yes -o IdentityAgent=none -o IdentitiesOnly=yes \
    -o GlobalKnownHostsFile=/dev/null -o UserKnownHostsFile=/run/auth04/keys/known_hosts \
    -o StrictHostKeyChecking=yes -o UpdateHostKeys=no \
    -i /run/auth04/keys/login -p 21404 "$@"
