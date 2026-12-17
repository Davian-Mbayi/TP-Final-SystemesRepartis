# TP4 : réponses aux questions

## Le déclencheur « Oreade - Split-brain suspecte » : quelles deux situations détecte-t-il ?

Expression : `avg(/n1/cluster.vip.local,#2)+avg(/n2/cluster.vip.local,#2)<>1`.

La clé `cluster.vip.local` vaut 1 sur le nœud qui porte la VIP, 0 sinon. En fonctionnement sain, la somme sur n1 et n2 vaut exactement 1. Le déclencheur se lève quand elle diffère de 1, ce qui recouvre deux situations opposées :

| Somme | Situation | Conséquence |
|---|---|---|
| **2** | La VIP est portée par **les deux nœuds à la fois** : vrai split-brain, chaque moitié du cluster se croit seule en charge | Deux nœuds répondent à la même adresse, les clients peuvent être servis par l'un ou l'autre, risque de données incohérentes |
| **0** | La VIP n'est portée **par aucun nœud** : le service est coupé (ressource arrêtée, cluster sans quorum, VIP non démarrée) | Service indisponible. Ce n'est pas un split-brain au sens strict, mais la même mesure le révèle |

Mesure du 17/12 : en désactivant le groupe `oreade_web` (`pcs resource disable`), la somme est tombée à 0 et le déclencheur s'est levé à 23:48:37, 22 s après la panne (23:48:15). Le déclencheur « VIP indisponible », qui exige 3 échecs consécutifs de la sonde HTTP, s'est levé à 23:48:57, après 42 s.

Les moyennes sur 2 mesures évitent une fausse alerte pendant une bascule normale : quand la VIP passe de n1 à n2, les valeurs instantanées valent brièvement (0, 0) ou (1, 1), mais leurs moyennes sur 2 mesures restent à 0,5 + 0,5 = 1.

## Différence entre `enabled` de l'agent et `enabled` de nginx

- **L'agent Zabbix (`zabbix-agent2`) doit être `enabled`** dans systemd : il démarre avec la machine. La supervision doit survivre à un redémarrage de n'importe quel nœud, et c'est précisément quand un nœud redémarre qu'on a besoin de la voir. Un agent non démarré se traduit, côté Zabbix, par un hôte injoignable, sans qu'on sache si c'est la machine ou l'agent.
- **nginx doit rester `disabled`** dans systemd : c'est Pacemaker qui décide où il tourne (ressource `oreade_nginx` du groupe `oreade_web`). S'il démarrait seul au boot, il pourrait tourner sur le nœud passif en même temps que sur le nœud actif, hors du contrôle du cluster. Pacemaker l'arrête alors parfois en conflit avec lui-même, et la VIP et le service pourraient diverger.

Le rôle Ansible `web` impose `enabled: false` pour nginx, le rôle `monitoring` impose `enabled: true` pour l'agent. Un `--check` propre sur les deux nœuds prouve que les deux règles sont respectées.
