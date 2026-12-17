# Contrôle conçu : « Votre page répond-elle vite, pas seulement juste ? »

## 1. La question d'exploitation et pourquoi elle compte pour un service réparti

Nos trois premiers déclencheurs répondent à « le service est-il disponible ? » et « la redondance est-elle intacte ? ». Aucun ne voit un service **lent mais correct** : la page répond encore `200`, le cluster est sain, la VIP est portée par un seul nœud, et pourtant les utilisateurs attendent.

Pour un service réparti, c'est le cas le plus insidieux. La lenteur peut venir d'un seul nœud (disque, réseau, charge) sans qu'aucune ressource Pacemaker ne tombe : Pacemaker ne bascule que sur une panne franche, jamais sur une dégradation. Un service lent reste donc sur son nœud lent, sans qu'aucune alerte n'existe.

## 2. L'item et le déclencheur

| Élément | Valeur |
|---|---|
| Hôte | `Zabbix server` (adm), la sonde est extérieure au cluster |
| Item | `VIP Oreade temps de reponse` |
| Type | Simple check, mesure faite par le serveur Zabbix, comme un client |
| Clé | `net.tcp.service.perf[http,192.168.56.100,80]` (secondes, 0 si le service ne répond pas) |
| Intervalle | 15 s |
| Déclencheur | `Oreade - VIP lente` |
| Expression | `min(/Zabbix server/net.tcp.service.perf[http,192.168.56.100,80],#4)>0.2` |
| Sévérité | **Average** |

**Seuil.** Le temps de réponse normal a été mesuré avant de choisir : 8 mesures `curl` entre 2,9 et 4,3 ms, et 1,7 ms côté Zabbix. Le seuil de 200 ms est plus de 50 fois la valeur normale : il ne bouge pas pour une variation ordinaire, mais détecte une vraie dégradation.

**Sévérité.** Average, et pas High : le service répond, aucun client n'est coupé, aucun risque pour les données. C'est une dégradation à traiter, pas une urgence nocturne. « VIP indisponible » et « Split-brain suspecte » restent les alertes High.

## 3. Preuve que ça fonctionne

Condition provoquée sur n1, le porteur de la VIP : 300 ms de délai ajoutés à l'envoi des paquets (`tc qdisc add dev enp0s8 root netem delay 300ms`), puis retirés (`tc qdisc del dev enp0s8 root`). Le délai de 300 ms reste très inférieur au délai de détection de Corosync (3 s), il ne met pas le cluster en danger. Vérification du retour à la normale : `tc qdisc show` ne mentionne plus `netem`.

Extrait de `/var/log/zabbix/alerts.log` :

```
2026-12-18 00:52:49 | PROBLEM : Oreade - VIP lente | Zabbix server - gravite Average - depuis 00:52:49
2026-12-18 00:53:35 | RESOLVED : Oreade - VIP lente | Zabbix server - gravite Average - depuis 00:52:49
```

Le délai a été ajouté à **00:51:57** et l'alerte s'est levée à **00:52:49** : **52 s de détection**, cohérent avec les 4 mesures consécutives lentes exigées (4 x 15 s, soit environ 1 minute au maximum). L'alerte s'est résolue à 00:53:35, sans intervention dans Zabbix, après le retrait du délai.

## 4. Risque de faux positif et comment il est limité

| Risque | Limite |
|---|---|
| Un pic isolé (une requête lente) | `min(...,#4)` exige 4 mesures consécutives au-dessus du seuil : un pic isolé ne déclenche rien |
| Une bascule normale (4 à 6 s) | Pendant la coupure, la sonde renvoie 0, donc `min` retombe à 0 : pas d'alerte. Une panne franche est déjà couverte par « VIP indisponible » |
| **La lenteur vient de la sonde, pas du service** | **Risque réel, non éliminé.** adm n'a que 1 Go de mémoire et héberge Zabbix, MariaDB et PHP : si adm est saturé, la mesure ralentit et l'alerte se lève à tort. Mitigation partielle : seuil à 200 ms, loin de la valeur normale. Piste d'amélioration : doubler la mesure depuis un nœud du cluster pour distinguer « le service est lent » de « la sonde est lente » |
| Seuil trop bas si la charge normale augmente | Le seuil a été fixé sur une mesure de nuit, lab au repos. À recalibrer si le trafic réel augmente |
