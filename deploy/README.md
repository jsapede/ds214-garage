# Déploiement sur le DS214

Cible vérifiée : DSM 7.1.1-42962, kernel `3.2.101`, `armv7l synology_armadaxp_ds214`, glibc 2.26.

## 1. Transférer le binaire

SFTP est désactivé sur DSM : `scp` échoue avec `subsystem request failed on channel 0`.
Passer par stdin :

```bash
ssh admin@<nas> 'cat > /volume1/Transfert/garage-new' < ./garage
```

## 2. Installer (en root)

```bash
mkdir -p /volume1/garage/{bin,meta} /volume1/garage-buckets
install -m 755 /volume1/Transfert/garage-new /volume1/garage/bin/garage
chown -R root:root /volume1/garage /volume1/garage-buckets
chmod 700 /volume1/garage /volume1/garage-buckets
```

Le répertoire reste **hors partage** : ni indexé, ni exposé en SMB. Conséquence à assumer : le compte
`admin` n'y lit rien, toute vérification passe par root : grouper lecture et action dans une seule
session sudo plutôt que d'en ouvrir plusieurs.

## 3. Config et service

```bash
cp garage.toml.example /volume1/garage/garage.toml
# renseigner <IP_TAILNET>, rpc_secret (openssl rand -hex 32), admin_token, metrics_token
chmod 600 /volume1/garage/garage.toml
```

Deux mécanismes de démarrage, même commande derrière. Sur le déploiement de référence, c'est le
script natif DSM qui tourne, parce que `/usr/local/etc` survit aux mises à jour du système alors que
DSM réécrit parfois `/etc` :

```bash
install -m 755 garage.sh /usr/local/etc/rc.d/garage.sh
/usr/local/etc/rc.d/garage.sh start
/usr/local/etc/rc.d/garage.sh status
netstat -tln | grep -E ':3900|:3901|:3903'
```

Attendu : `running pid=<n> file=0`, puis `0.0.0.0:3900`, `0.0.0.0:3901`, `127.0.0.1:3903` en LISTEN.
Le script couvre `start`, `stop`, `restart`, `status`, et lance une surveillance (voir §7).

Repli systemd, pour un DSM qui la respecte :

```bash
cp garage.service /etc/systemd/system/garage.service
systemctl daemon-reload
systemctl enable garage          # --now N'EXISTE PAS sur ce systemd
systemctl start garage
systemctl is-active garage
```

Note mesurée : `RequiresMountsFor=/volume1/garage` **n'empêche pas** le démarrage ici (`enabled` +
`active` constatés). Si l'unité reste un jour en `activating`, retirer cette ligne, car DSM ne déclare pas
`/volume1` comme unité `.mount`.

## 4. Prérequis : `/dev/net/tun` + `tailscaled` en root

Le paquet Tailscale de DSM lance `tailscaled` **sans `CAP_NET_ADMIN`**, et ce modèle n'expose pas
`/dev/net/tun` : le démon se rabat en mode **userspace**. Symptôme côté Garage : le nœud accepte les
connexions entrantes mais ne peut pas rappeler ses pairs, donc il apparaît en `?` / `N/A` chez les
autres, et la CLI sort :

```bash
GARAGE_CONFIG_FILE=/volume1/garage/garage.toml garage status
# Error: Unable to connect to destination RPC host. ...
# connect to <IP_TAILNET>:3901 timed out
```

…alors que le service écoute. Correctif, en scripts natifs DSM (aucune édition du paquet) :

```sh
# /usr/local/etc/rc.d/tailscaled-root.sh
insmod /lib/modules/tun.ko 2>/dev/null
mkdir -p /dev/net && [ -e /dev/net/tun ] || mknod /dev/net/tun c 10 200
chmod 666 /dev/net/tun
/var/packages/Tailscale/target/bin/tailscaled --tun=tailscale0 &
```

Côté Garage, ne pas écrire un lanceur minimal : utiliser `garage.sh` (§3), qui démarre le serveur,
tient un journal en ajout et surveille le service.

Contrôle, dans cet ordre : `ls -l /dev/net/tun`, `ip -4 addr show tailscale0` (attendu `100.64.0.x/32`
UP), `ping <IP_TAILNET>`, puis `tailscale debug prefs | grep -i userspace` (attendu : pas de `true`).

Si le symptôme revient malgré tout, `GARAGE_RPC_PUBLIC_ADDR` **n'a aucun effet** en v2.6.0 (testé avec
`127.0.0.1` puis avec l'IP LAN). Repli de diagnostic : une copie locale de la config, sans toucher à
celle du service :

```bash
sed "s/<IP_TAILNET>/127.0.0.1/" /volume1/garage/garage.toml > /root/g-local.toml
chmod 600 /root/g-local.toml
GARAGE_CONFIG_FILE=/root/g-local.toml /volume1/garage/bin/garage status
```

```
==== HEALTHY NODES ====
ID                Hostname  Address           Tags  Zone          Capacity    DataAvail  ResyncQueue  Version
<node-id>         <host>    <ip>:3901               <zone>        <capacité>  <espace>   <n>          <version>
```

`rpc_public_addr` doit rester l'adresse par laquelle les **pairs** joignent ce nœud : ne pas la
remplacer par `127.0.0.1` dans le fichier du service.

## 5. Adhérer à la grappe

`garage status` liste les nœuds vus avec leur `zone`, leur `capacity` et le `replication_factor` effectif
de la grappe. Un test qui prouve vraiment le quorum n'est pas `garage status` mais une écriture S3 réelle :
`PUT` d'un objet via l'endpoint S3 d'un nœud, vérification qu'il apparaît sur les autres (`du -sh` du
`data_dir`), puis suppression. Sans ce test, on ne sait pas si le cluster réplique.

**Piège de dimensionnement** : en RF=3, chaque objet existe sur les trois nœuds, donc la capacité utile
est celle du **plus petit**. Si les sites ont des tailles très différentes : passer en **RF=2**, et/ou
donner au petit nœud un **disque dédié** pour `data_dir` (montage propre, jamais le disque système) afin
qu'il garde un rôle avec une capacité déclarée modeste. Dernière possibilité si un site n'a rien à offrir :
le laisser **sans rôle**, il reste un endpoint S3 qui relaie vers les porteurs.

Rappels d'application : les capacités se déclarent **sous** le libre réel de chaque nœud, et chaque
changement de rôle passe par `layout assign` puis `layout apply --version N`.

Le même `rpc_secret` sur tous les nœuds, sinon message identique à celui du §4.

```bash
CFG=/root/g-local.toml
garage -c $CFG status                                   # node-id (16 hex)
garage -c $CFG layout assign -z <zone> -c <capacité> <node-id>
garage -c $CFG layout show                              # relire avant d'appliquer
garage -c $CFG layout apply --version 1
garage -c $CFG layout show                              # version incrémentée, rôle assigné
```

- **Zone** = site ou baie. Garage ne met jamais deux copies du même objet dans une zone : c'est la zone
  qui porte la tolérance de panne, pas le nombre de nœuds.
- **Capacité déclarée** : rester nettement sous le libre réel (exemple : un `/volume1` de 1,8 To avec
  ~1,1 To libres).
  Trop généreuse, Garage remplit le disque et tombe.
- **`replication_factor`** : 3 ⇒ trois zones distinctes ; 2 ⇒ une copie par site ; 1 ⇒ aucune redondance.
  Un `replication_factor` supérieur au nombre de nœuds disponibles fait échouer la création de bucket.
- **N'activer au boot qu'après l'adhésion** : un nœud inscrit au layout mais arrêté fait échouer les
  écritures de toute la grappe.

## 6. Coexistence avec un nœud TrueNAS

Un nœud issu du catalogue TrueNAS (`garage` community, v2.6.0, ports 30186-30190) rejoint la même
grappe si : même version mineure, même `rpc_secret`, et `rpc_public_addr` de chaque côté = l'adresse
que l'autre sait joindre.

Sans ça, chaque nœud répond en local : l'API S3 renvoie `403 AccessDenied` (normal, aucune clé) et
l'admin renvoie `Layout not ready` (aucun layout appliqué). Ce n'est pas un bug : c'est deux nœuds
isolés. `garage status` sur chacun donne la liste des pairs réellement vus.

## 7. Supervision et reprise après incident

### Le piège : un service vivant qui ne travaille plus

Constaté sur le déploiement de référence. Après une perte momentanée des liens RPC avec un pair, les
workers de synchronisation de Garage s'arrêtent sur erreur et **ne redémarrent pas**. Le processus
reste vivant, l'API admin répond, `garage status` rend le nœud `HEALTHY`, le compteur d'erreurs de
resync reste à zéro, et pourtant la file ne bouge plus : le nœud ne réplique plus rien.

Les lignes à chercher dans le journal, avant que le binaire ne soit redémarré :

```
ERROR garage_table::sync: Could not reach quorum of 2 (sets=Some(1)).
1 of 2 request succeeded, others returned errors:
["<node-id>: Network error: Not connected: <node-id>"]
ERROR garage_util::background::worker: Error in worker block_ref sync (TID 48)
WARN  garage_net::peering: Too many failed pings from <node-id>, closing connection
ERROR garage_net::error: ServerError: Handshake error: i/o: unexpected end of file
```

Le diagnostic se fait par élimination, dans cet ordre : la file est-elle figée sur deux relevés
espacés, le réseau répond-il (`nc` sur le port RPC de chaque pair), le processus consomme-t-il encore
du CPU, et le compteur de coredumps bouge-t-il dans `/var/log/messages`. Une file stable, zéro erreur,
zéro trafic et aucun coredump désignent des workers morts, pas un problème réseau ni un binaire
incompatible.

Correctif immédiat, mesuré : redémarrer le service fait repartir les workers, la file est descendue de
5 630 à 52 en une minute. Les blocs restants, une cinquantaine, sont des références que le nœud ne
peut pas récupérer auprès de ses pairs ; ils restent stables et ne bloquent ni le cluster ni les
objets du bucket.

### Ce que fait `garage.sh`

- journal en **ajout** : tronquer le log au démarrage efface la trace de l'incident, c'est le premier
  obstacle au diagnostic
- `status` : indique le pid et la file utile, au lieu de chercher le processus à la main
- surveillance toutes les `INTERVAL` secondes (600 par défaut) : relance si le processus a disparu ou
  si la file utile dépasse `THRESHOLD` et n'a pas bougé d'un relevé à l'autre
- comptage des coredumps dans `/var/log/messages` : un nouveau coredump est journalisé et, si un relais
  de notification est configuré, signalé

La file utile se calcule comme la longueur de la file de resync moins les blocs déjà en erreur, pour
que les blocs irrécupérables ne déclenchent pas un redémarrage en boucle.

Renseigner `NOTIFY_URL` (et le jeton dans `/volume1/garage/.notify_token`, 600 root) pour être
prévenu ; laisser vide pour se contenter du journal. Le diagnostic complet se fait avec
`/volume1/garage/bin/garage -c /volume1/garage/garage.toml stats`.

```bash
/usr/local/etc/rc.d/garage.sh status
/usr/local/etc/rc.d/garage.sh test-notify
tail -20 /var/log/garage.log
```

### Exposer les métriques à un Prometheus distant

Garage expose `/metrics` sur l'API admin, sans authentification si `metrics_token` n'est pas défini.
Par défaut `api_bind_addr = "127.0.0.1:3903"` dans l'exemple de configuration, donc le nœud est
invisible pour un Prometheus qui tourne ailleurs. Pour le collecter, écouter sur l'IP joignable et
garder un `metrics_token` :

```toml
[admin]
api_bind_addr = "<IP_LAN>:3903"
metrics_token = "<jeton>"
```

Côté Prometheus, le jeton se passe par fichier, pas dans le YAML :

```yaml
  - job_name: "garage_ds214"
    metrics_path: /metrics
    authorization:
      type: Bearer
      credentials_file: /config/metrics_token_ds214
    static_configs:
      - targets: ["<IP_LAN>:3903"]
        labels:
          app: "garage"
```

Garage n'expose que six métriques par nœud, et seulement pour le nœud interrogé : il faut une cible
par nœud si l'on veut la capacité de chacun.

## 8. Sauvegarde minimale

Le nœud ne vaut que par son layout : `metadata_dir` contient `node_key` (identité du nœud, 600) et
`db.sqlite`. Sauvegarder au minimum `cluster_layout`, `node_key` et la config ; sans `node_key`, le
nœud change d'identité et doit être réinscrit au layout.
