#!/bin/bash
# Appele par Zabbix : $1 = destinataire, $2 = sujet, $3 = message
msg=$(printf '%s' "$3" | tr '\n' ' ')
printf '%s | %s | %s\n' "$(date '+%F %T')" "$2" "$msg" >> /var/log/zabbix/alerts.log
