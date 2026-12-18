# Runbook d'astreinte : OreadeTrack


| Élément | Où |
|---|---|
| Service (VIP) | `http://192.168.56.100/` (santé : `/health`, doit répondre `ok`) |
| Nœuds du cluster | `n1` (192.168.56.11), `n2` (192.168.56.12), cluster Pacemaker `oreade-ha` |
| Supervision | `http://192.168.56.10:8080`, tableau de bord « Oreade - Exploitation » |
| Journal des alertes | `/var/log/zabbix/alerts.log` |
| Exécuter une commande sur les deux nœuds | `ansible cluster -a '<commande>'` |



**Ordre de recherche, du plus proche du client au plus profond.** 

| Couche | Question | Commande |
|---|---|---|
| 1. Client | La VIP répond-elle, et la page aussi ? | `curl -s -m 3 http://192.168.56.100/health` puis `curl -s -o /dev/null -w '%{http_code}\n' http://192.168.56.100/` (attendu `ok` puis `200`) |
| 2. Ressource cluster | Où et dans quel état est le groupe `oreade_web` ? | `ansible n1 -a 'pcs status'` |
| 3. Appartenance et quorum | Les deux nœuds se voient-ils ? | `ansible cluster -a 'crm_node -l'` |
| 4. Réseau | La VIP est-elle sur la bonne carte, une seule fois ? | `ansible cluster -a 'ip -4 -br addr show enp0s8'` |
| 5. Service local | nginx répond-il sur le porteur, et lit-il ses fichiers ? | `ansible cluster -a 'systemctl is-active nginx'` ; `ansible <porteur> -a 'tail -5 /var/log/nginx/error.log'` ; `ansible cluster -a 'stat -c "%n %U:%G %a" /var/www/oreade/index.html'` (attendu `root:root 644` sur les deux nœuds) |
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
5. **Chercher la cause de la partition** : `ansible cluster -a 'corosync-cfgtool -s'` (attendu lien `connected` vers l'autre nœud) ; `ansible n1 -a 'timeout 6 tcpdump -ni enp0s8 -c 3 udp port 5405'` puis la même sur `n2` (attendu des paquets dans **les deux sens** ; si un nœud reçoit sans émettre, un filtrage local l'empêche) ; `ansible cluster -a 'nft list ruleset'` (attendu : aucune table que vous ne reconnaissez pas). Le `ping` entre nœuds ne suffit pas : il peut passer alors que Corosync (UDP 5404-5405) est bloqué.
**Actions autorisées** : **lever la cause de la partition** trouvée à l'étape 5 (par exemple supprimer la règle de filtrage inconnue : `ssh ansible@<nœud> 'sudo nft delete table inet <nom>'`). Quand les nœuds se retrouvent, Pacemaker réconcilie seul le groupe et laisse la VIP sur un seul nœud (pas forcément celui d'avant : c'est normal). Puis vider le cache ARP du poste qui teste : `sudo ip neigh flush 192.168.56.100` sur adm. **Dernier recours seulement**, si la cause n'est pas trouvée et que le doublon persiste : après avoir désigné le porteur légitime, retirer l'adresse sur l'autre nœud (`ansible <nœud-parasite> -a 'ip addr del 192.168.56.100/24 dev enp0s8'`).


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

---

## Cas sans alerte : la VIP répond `ok` mais la page est en erreur (403, 404, 500)

**Ce que ça veut dire** : le service tourne et le cluster est sain, mais la page d'accueil ne s'affiche pas. Aucune alerte Zabbix n'est levée dans ce cas (constaté lors d'ORE-2041) : c'est un utilisateur qui le signale.
**Impact client probable** : service dégradé, page d'accueil inaccessible.
**Premières vérifications** :
1. `ansible n1 -a 'pcs status'` : le cluster est généralement sain dans ce cas : repérer le nœud porteur.
2. `ansible <porteur> -a 'tail -5 /var/log/nginx/error.log'` : la cause y est écrite (`Permission denied`, `No such file`...). **Journal d'erreur vide ne veut pas dire « pas de panne »** : `ansible <porteur> -a 'tail -8 /var/log/nginx/access.log'` montre les codes réellement renvoyés (un `503` voulu par la configuration n'y laisse aucune erreur). Vérifier aussi `X-Served-By` (`curl -sD- -o /dev/null http://192.168.56.100/ | grep -i served`) : le même nœud partout désigne un nœud instable, deux nœuds différents un doublon de VIP.
3. `ansible cluster -a 'stat -c "%n %U:%G %a" /var/www/oreade/index.html'` : attendu `root:root 644` sur les deux nœuds.
4. `ansible-playbook site.yml --check --diff` : montre l'écart exact avec le code.
**Actions autorisées** : `ansible-playbook site.yml` (rétablit l'état du code, sans rien redémarrer).
**À ne surtout pas faire** : `chmod` à la main sur le nœud, redémarrer nginx, basculer le service sans comprendre.
**Escalade** : au responsable d'exploitation si `site.yml` ne rétablit pas la page.
