# Post-mortem ORE-2042 : split-brain du cluster oreade-ha


## 1. Résumé

Le 18/12/2026 vers 11:08, la communication du cluster (Corosync) entre n1 et n2 a été coupée par une règle de pare-feu `nftables` posée sur n2. Chaque nœud s'est cru seul et a gardé le service : la VIP `192.168.56.100` s'est retrouvée portée par **les deux nœuds** (split-brain). Zabbix l'a détecté en 7 s (cluster dégradé) et 10 s (split-brain suspecté). La cause a été retirée à 11:17:23, sans redémarrer de machine, et Pacemaker a réconcilié le groupe tout seul sur n2.


## 2. Impact

- **Client** : aucune erreur visible. La VIP répondait `200` en continu (les deux nœuds servaient la page), donc un utilisateur ne voyait rien.
- **Risque** : deux nœuds se croyant propriétaires du service. OreadeTrack sert ici une page statique, la divergence de données est donc nulle en pratique ; avec une application qui écrit, elle aurait été réelle et silencieuse.
- **Durée** : du lien tombé (11:08:08) à la cause retirée (11:17:23), soit environ 9 min 15 s. Interruption de service pendant la réconciliation : non mesurée.

## 3. Chronologie

Chaque ligne cite sa source. Les heures viennent de `chronologie.log` (« note »), du journal `journalctl -u corosync` de n1, ou du frontend Zabbix.

| Heure | Événement | Source |
|---|---|---|
| 11:07:26 | Première tentative d'injection : erreur de syntaxe `nft`, rien n'est appliqué | `chronologie.log` ; sortie `nft` : `syntax error, unexpected '}'` |
| (non consignée) | Seconde tentative d'injection : table `inet inject` créée sur n2. L'heure exacte n'a pas été notée ; le premier effet observé date de 11:08:08 | sortie de la commande, puis `nft list ruleset` |
| 11:08:08 | Le lien Corosync vers l'hôte 2 tombe : `link: host: 2 link: 0 is down` | `journalctl -u corosync` sur n1 |
| 11:08:13 | Nouvelle appartenance formée sans n2 : `A new membership (1.57) was formed. Members left: 2` | `journalctl -u corosync` sur n1 |
| 11:08:15 | Zabbix lève **Oreade - Cluster degrade** (7 s après la rupture) | frontend Zabbix, Monitoring > Problems |
| 11:08:18 | Zabbix lève **Oreade - Split-brain suspecte** (10 s après la rupture) | frontend Zabbix, Monitoring > Problems |
| 11:08:47 | Constat : la VIP est sur n1 **et** sur n2 ; `crm_node -l` donne `n2 lost` côté n1 et `n1 lost` côté n2 ; la VIP répond `200` | `chronologie.log`, sorties `ip -4 -br addr`, `crm_node -l`, `pcs status` |
| 11:11:25 | Bissection : `ping` n1 vers n2 et n2 vers n1 à 0 % de perte ; liens Corosync `disconnected` des deux côtés ; `arping` voit deux adresses MAC (`08:00:27:0E:85:30`, `08:00:27:F9:4D:11`) | `chronologie.log`, sorties `ping`, `corosync-cfgtool -s`, `arping` |
| 11:12:53 | Test : n2 reçoit les paquets Corosync de n1 mais n'en émet aucun ; `nft list ruleset` sur n2 montre la table `inet inject` avec deux règles `drop` sur les ports UDP 5404-5405 | `chronologie.log`, sorties `tcpdump` et `nft list ruleset` |
| 11:17:23 | Correction : `nft delete table inet inject` sur n2 | `chronologie.log` |
| 11:18:09 | Vérification : deux nœuds `member`, `Online: [ n1 n2 ]`, groupe `Started` sur n2, VIP sur n2 seul, une seule adresse MAC, `200` | `chronologie.log`, sorties `crm_node -l`, `pcs status`, `ip -4 -br addr`, `arping` |

## 4. Cause racine

**Cause déclenchante** : une règle `nftables` locale à n2 (table `inet inject`) supprimant le trafic UDP 5404-5405 échangé avec n1. C'est l'événement qui a coupé les nœuds.

**Cause racine** : le cluster est configuré pour qu'un nœud isolé **continue de démarrer le service seul**. La coupure n'est que le déclencheur : toute partition entre les nœuds (câble, commutateur, pare-feu, saturation) aurait produit le même split-brain.

**Questions:**

1. **Pourquoi la VIP était-elle sur deux nœuds ?** Parce que chaque nœud, se croyant seul, a démarré le groupe `oreade_web` pour lui-même.
2. **Pourquoi chaque nœud s'est-il cru seul ?** Parce que Corosync a perdu l'autre : le lien est tombé à 11:08:08, le trafic UDP 5404-5405 étant supprimé par la règle `nftables` de n2.
3. **Pourquoi un nœud isolé a-t-il démarré le service au lieu de s'arrêter ?** Parce que le cluster est configuré avec `two_node: 1` (un nœud seul conserve le quorum), `no-quorum-policy=ignore` et `stonith-enabled=false` (TP2) : un nœud qui perd l'autre ne perd jamais le droit d'agir, et rien ne force l'autre à s'arrêter.
4. **Pourquoi cette configuration ?** C'est un choix de conception du lab, fait pour qu'un cluster à deux nœuds reste actif en cas de perte de l'autre sans arbitre ni mécanisme d'arrêt forcé. Il privilégie la **disponibilité** au détriment de la **cohérence**. Le troisième vote (qdevice) et le fencing n'ont pas été mis en place.
5. **Pourquoi ce risque n'a-t-il pas été traité avant l'incident ?** Il n'a pas été évalué ni consigné comme risque accepté : aucune revue d'exploitabilité de la configuration HA n'a nommé le split-brain comme scénario de panne, et le code Ansible ne gère ni le pare-feu ni la configuration du cluster, donc aucune dérive de ce côté n'est détectée.

## 5. Ce qui a bien fonctionné

- **La détection** : Zabbix a vu l'incident en 7 et 10 secondes, sans intervention humaine, grâce aux deux clés `cluster.nodes.online` et `cluster.vip.local` du rôle `monitoring`.
- **La bissection par couches** du runbook a isolé le problème en quelques minutes : le réseau était sain (`ping`), le défaut ne touchait que le trafic Corosync.
- **La réparation propre** : en retirant la cause, sans redémarrer de machine ni toucher à la VIP, Pacemaker a réconcilié le groupe tout seul.
- **La chronologie tenue en direct** a permis de sourcer chaque ligne ci-dessus.

## 6. Ce qui a mal fonctionné

- **Le client ne voyait rien** : un split-brain renvoie `200` en continu. Seule la supervision du cluster l'a vu ; le contrôle de la VIP, lui, est resté vert.
- **Le runbook conseillait la mauvaise réparation** : la fiche « Split-brain suspecte » proposait d'abord de retirer la VIP à la main. Corrigé dans cette version : on lève la cause de la partition en premier.
- **Délai de 4 min** entre la fin des vérifications (11:12:53) et la correction (11:17:23), passées à rédiger la fiche avant de réparer, comme la méthode l'exige.
- **Une première injection ratée** (erreur de syntaxe), sans conséquence sur le cluster.
- **Aucun contrôle ne couvre le pare-feu** : si la règle avait été posée par erreur et non par exercice, rien n'aurait signalé sa présence avant la coupure.

## 7. Actions correctives

| # | Action | Type | Priorité | Responsable | Échéance |
|---|---|---|---|---|---|
| 1 | Mettre en place un **fencing** (stonith) : un nœud isolé est arrêté de force par l'autre ou par la plateforme avant de pouvoir reprendre le service. Agent adapté au lab (VirtualBox) puis à la production | Technique | Haute | Exploitation | avant la mise en production |
| 2 | Ajouter un **troisième vote** (`qdevice` sur adm) et passer `no-quorum-policy` à `stop` : le nœud en minorité perd le quorum et s'arrête au lieu de continuer | Technique | Haute | Exploitation | avant la mise en production |
| 3 | **Gérer le pare-feu par le code Ansible** (rôle dédié) : toute table `nftables` non prévue apparaît dans `ansible-playbook site.yml --check` | Technique | Moyenne | Exploitation | sous un mois |
| 4 | **Surveiller le lien Corosync** dans Zabbix (état `connected` de `corosync-cfgtool -s`) en plus du nombre de nœuds | Technique | Moyenne | Exploitation | sous un mois |
| 5 | **Procédure de changement** : toute modification de pare-feu ou de configuration du cluster passe par une demande consignée, une relecture par un second ingénieur et une fenêtre de maintenance annoncée à l'astreinte | **Non technique** | Haute | Responsable d'exploitation | immédiat |
| 6 | **Exercice de crise** trimestriel (panne injectée, astreinte qui suit le runbook), avec correction du runbook à l'issue, comme fait ici | **Non technique** | Moyenne | Responsable d'exploitation | trimestriel |
| 7 | Corriger le runbook : chercher la cause de la partition avant de toucher à la VIP | Technique | Haute | Exploitation | **fait** (fiche « Split-brain suspecte » mise à jour) |

Les actions 1 et 2 s'attaquent à la cause racine ; les actions 3 et 4 à la détection de la cause déclenchante ; les actions 5 et 6 à l'organisation.

## 8. Leçons retenues

- Un cluster à deux nœuds sans fencing ni troisième vote **choisit la disponibilité** : en cas de coupure, il peut se retrouver à deux maîtres. C'est une décision à prendre en connaissance de cause, pas un défaut à découvrir pendant un incident.
- Un `ping` qui passe ne prouve pas que le cluster communique : Corosync utilise ses propres ports (UDP 5404-5405) qu'un filtrage peut couper seuls. Le diagnostic doit regarder le trafic du cluster, pas seulement le réseau.
- Une supervision qui compare l'état des deux nœuds (somme de `cluster.vip.local`) détecte ce que ni le client ni un contrôle de la VIP ne voient.
- En l'absence d'alerte, la chronologie notée en direct reste la source la plus fiable du post-mortem.
