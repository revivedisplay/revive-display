#!/bin/bash
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)" || exit 1
exec ssh -i reviveos/keys/reviveos-test -o UserKnownHostsFile=reviveos/keys/known_hosts -o ConnectTimeout=8 -o BatchMode=yes root@iMac3.local "$@"
