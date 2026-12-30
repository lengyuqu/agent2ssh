#!/bin/sh
set -eu

test "$#" -eq 2 || exit 64
case_id=$1
mode=$2
case "$case_id" in ''|*[!a-z0-9-]*) exit 64 ;; esac
case "$mode" in ok|io|nonzero|hold) ;; *) exit 64 ;; esac

log=/run/auth04/observations/$case_id
identity=$(id -un)
printf 'start user=%s ruid=%s euid=%s pid=%s\n' "$identity" "$(id -ru)" "$(id -u)" "$$" >> "$log"
printf 'business-start user=%s\n' "$identity"
trap 'printf "signal=hup\n" >> "$log"; exit 129' HUP
trap 'printf "signal=term\n" >> "$log"; exit 143' TERM
printf 'business-stdout\n'
printf 'business-stderr\n' >&2
status=0

case "$mode" in
    io)
        printf 'Password:\n'
        printf '业务探针等待标记 auth04-business-input\n'
        if IFS= read -r line; then
            if [ "$line" = auth04-business-input ]; then
                result=marker
            else
                result=other
            fi
        else
            result=eof
        fi
        printf 'business-input=%s\n' "$result" | tee -a "$log"
        ;;
    nonzero)
        status=37
        ;;
    hold)
        sleep 5
        ;;
esac

printf 'finish status=%s\n' "$status" >> "$log"
exit "$status"
