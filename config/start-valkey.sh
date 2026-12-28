#!/bin/sh
# The password stays in a mounted Podman secret and a private in-container config file.
set -eu
password=$(cat /run/secrets/n8n-valkey-password)
case ${1:-} in
  start)
    umask 077
    printf 'bind 0.0.0.0\nprotected-mode yes\nport 6379\ndir /data\nappendonly yes\nrequirepass %s\n' "$password" >/tmp/n8n-valkey.conf
    chown valkey:valkey /tmp/n8n-valkey.conf
    exec setpriv --reuid=valkey --regid=valkey --clear-groups -- valkey-server /tmp/n8n-valkey.conf
    ;;
  health)
    # valkey-cli has no reply limit of its own (its -t option covers only the connection). The
    # limit sits on valkey-cli itself: the busybox timeout of the image signals only the program
    # it starts, so a limit around this script would leave a hung valkey-cli behind (the health
    # check's own timeout 5 is the outer bound; tests/dryrun.local.sh check 3 requires both).
    reply=$(REDISCLI_AUTH=$password timeout 4 valkey-cli -h 127.0.0.1 ping) && [ "$reply" = PONG ]
    ;;
  *) exit 2 ;;
esac
