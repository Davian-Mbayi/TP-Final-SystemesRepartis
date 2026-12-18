#!/bin/bash
# Sonde la VIP toutes les 0,5 s. Code 000 = pas de reponse.
while true; do
    sleep 0.5 &
    code=$(curl -s -o /dev/null --max-time 0.4 -w '%{http_code}' http://192.168.56.100/)
    echo "$(date +%T.%3N) $code"
    wait $!
done

