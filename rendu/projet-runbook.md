# Runbook d'astreinte : OreadeTrack


| Élément | Où |
|---|---|
| Service (VIP) | `http://192.168.56.100/` (santé : `/health`, doit répondre `ok`) |
| Nœuds du cluster | `n1` (192.168.56.11), `n2` (192.168.56.12), cluster Pacemaker `oreade-ha` |
| Supervision | `http://192.168.56.10:8080`, tableau de bord « Oreade - Exploitation » |
| Journal des alertes | `/var/log/zabbix/alerts.log` |
| Exécuter une commande sur les deux nœuds | `ansible cluster -a '<commande>'` |



**Ordre de recherche, du plus proche du client au plus profond.** Arrêtez-vous à la première couche anormale.

| Couche | Question | Commande |
|---|---|---|
| 1. Client | La VIP répond-elle ? | `curl -s -m 3 http://192.168.56.100/health` |
| 2. Ressource cluster | Où et dans quel état est le groupe `oreade_web` ? | `ansible n1 -a 'pcs status'` |
| 3. Appartenance et quorum | Les deux nœuds se voient-ils ? | `ansible cluster -a 'crm_node -l'` |
| 4. Réseau | La VIP est-elle sur la bonne carte, une seule fois ? | `ansible cluster -a 'ip -4 -br addr show enp0s8'` |
| 5. Service local | nginx répond-il sur le porteur ? | `ansible cluster -a 'systemctl is-active nginx'` |
| 6. Système | Disque, mémoire, charge | `ansible cluster -a 'df -h /'` |
| 7. Conformité | Le code Ansible est-il respecté ? | `ansible-playbook site.yml --check` |

---

## Alerte : Oreade - VIP indisponible -- sévérité High

**Ce que ça veut dire** : le service ne répond plus à l'adresse que les clients utilisent, trois mesures de suite (environ 30 s).
**Impact client probable** : service coupé.
**Premières vérifications** (dans l'ordre) :
1. `curl -s -m 3 http://192.168.56.100/health` : attendu `ok`. Si ça répond maintenant, la coupure était brève : noter l'heure et passer à la vérification 4.
2. `ansible n1 -a 'pcs status'` : attendu `Online: [ n1 n2 ]` et le groupe `oreade_web` en `Started` (une ligne `oreade_vip`, une ligne `oreade_nginx`, sur le même nœud). Une ligne `Stopped` ou `Failed` indique la ressource en cause.
3. `ansible cluster -a 'ip -4 -br addr show enp0s8'` : la VIP `192.168.56.100` doit apparaître **sur un seul nœud**, le même que celui indiqué par `pcs status`.
4. `ansible n1 -a 'pcs resource config oreade_web'` puis `ansible n1 -a 'pcs constraint --full'` : attendu aucune contrainte oubliée (`Location Constraints:` vide). Une ressource désactivée à la main apparaît avec `Stopped (disabled)`.
**Actions autorisées** sans escalade : si le groupe est `Stopped (disabled)` parce que quelqu'un l'a désactivé : `ansible n1 -a 'pcs resource enable oreade_web'` ; si une ressource est `Failed` : `ansible n1 -a 'pcs resource cleanup oreade_web'`, **une seule fois**, **après** avoir relevé la cause dans `pcs status`.
**À ne surtout pas faire** : démarrer nginx ou ajouter l'adresse VIP à la main (`ip addr add`), redémarrer un nœud, lancer `pcs resource cleanup` en boucle (il efface l'historique de pannes qu'il faut lire).
**Escalade** : au responsable d'exploitation si la VIP ne répond pas 10 minutes après l'alerte, ou immédiatement si `pcs status` n'affiche qu'un nœud ou aucun.

---

## Alerte : Oreade - Cluster degrade -- sévérité Average

**Ce que ça veut dire** : au moins un nœud n'est plus vu comme membre du cluster : il n'y a plus de redondance, le service peut encore tourner sur le nœud restant.
**Impact client probable** : aucun tant que le nœud restant tient, dégradé si c'est celui qui portait déjà la charge.
**Premières vérifications** :
1. `ansible cluster -a 'crm_node -l'` : attendu deux lignes `member` sur chaque nœud. Un nœud `lost` ou une réponse manquante indique celui qui est parti.
2. `ansible n1 -a 'pcs status'` (ou `n2` si `n1` ne répond pas) : attendu `Online: [ n1 n2 ]`. Un nœud `OFFLINE` ou `standby` y est écrit en clair.
3. `ansible cluster -a 'corosync-cfgtool -s'` : attendu liens `connected` vers l'autre nœud.
4. `ping -c 3 192.168.56.11` et `ping -c 3 192.168.56.12` depuis adm : attendu 0 % de perte. Une perte indique un problème réseau et pas de service.
**Actions autorisées** : si le nœud est en standby par erreur : `ansible n1 -a 'pcs node unstandby <nom>'` ; relever l'heure et la cause avant toute autre action.


---

## Alerte : Oreade - Split-brain suspecte -- sévérité High

**Ce que ça veut dire** : la VIP n'est pas portée par exactement un nœud. Elle est soit sur les deux à la fois, soit sur aucun.
**Impact client probable** : données incohérentes si elle est sur les deux ; service coupé si elle n'est sur aucun.
**Premières vérifications** :
1. `ansible cluster -a 'ip -4 -br addr show enp0s8'` : attendu la VIP `192.168.56.100` sur **un seul** nœud. Compter : deux fois la VIP, ou aucune, confirme l'alerte.
2. `ansible cluster -a 'crm_node -l'` : attendu les deux nœuds `member` des deux côtés. Un nœud qui se voit seul est en partition.
3. `ansible n1 -a 'pcs status'` : attendu un seul porteur pour le groupe `oreade_web`. Comparer avec ce que montre l'étape 1 : une adresse présente sur un nœud où Pacemaker ne la place pas est une adresse **parasite**.
4. `ansible cluster -a 'ip -4 addr show enp0s8'` : une VIP posée par Pacemaker porte `brd` ; une VIP posée par un autre service (keepalived, manuel) n'en porte pas.
**Actions autorisées** : aucune modification tant que l'étape 3 n'a pas désigné le porteur légitime. Ensuite seulement, retirer l'adresse parasite **sur le nœud qui n'est pas le porteur légitime**, puis vider le cache ARP du poste qui teste : `ansible <nœud-parasite> -a 'ip addr del 192.168.56.100/24 dev enp0s8'` puis `ip neigh flush 192.168.56.100` sur adm.


---

## Alerte : Oreade - VIP lente -- sévérité Average

**Ce que ça veut dire** : le service répond, mais plus de 200 ms par réponse depuis au moins une minute, alors qu'il répond en quelques millisecondes d'habitude.
**Impact client probable** : dégradé (pages lentes, pas de coupure).
**Premières vérifications** :
1. `for i in 1 2 3 4 5; do curl -s -o /dev/null -w '%{time_total} ' http://192.168.56.100/health; done; echo` : attendu des valeurs d'environ 0,003 s. Des valeurs au-dessus de 0,2 s confirment l'alerte.
2. `ansible n1 -a 'pcs status'` : relever **quel nœud porte la VIP** ; c'est lui qui est lent.
3. `ansible cluster -a 'uptime'` et `ansible cluster -a 'df -h /'` : attendu une charge inférieure à 1 et un disque inférieur à 90 %.
4. `ansible <porteur> -a 'tc qdisc show dev enp0s8'` : attendu `fq_codel`. Une ligne `netem` signale un délai artificiel resté en place (test oublié).
5. Vérifier d'abord que adm n'est pas lui-même saturé (`free -m`, `uptime`) : la mesure est faite depuis adm, une machine chargée peut fausser le résultat.
**Actions autorisées** : retirer un délai oublié (`ansible <porteur> -a 'tc qdisc del dev enp0s8 root'`).
**À ne surtout pas faire** : basculer le service avec `pcs resource move` sans avoir compris pourquoi il est lent, redémarrer nginx, modifier le seuil pour faire taire l'alerte.
**Escalade** : au responsable d'exploitation si la lenteur dure plus de 30 minutes sans cause identifiée.
