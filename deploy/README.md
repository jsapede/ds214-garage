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

cp garage.service /etc/systemd/system/garage.service
systemctl daemon-reload
systemctl enable garage          # --now N'EXISTE PAS sur ce systemd
systemctl start garage
systemctl is-active garage
netstat -tln | grep -E ':3900|:3901|:3903'
```

Attendu : `active`, puis `0.0.0.0:3900`, `0.0.0.0:3901`, `127.0.0.1:3903` en LISTEN.

Sur le déploiement de référence, le démarrage au boot est assuré par un **script natif DSM**
`/usr/local/etc/rc.d/garage.sh` (voir §4) plutôt que par l'unité systemd : DSM réécrit parfois la
partition système lors de ses mises à jour, alors que `/usr/local/etc` survit. Les deux mécanismes
lancent la même commande. Garder l'unité pour un DSM qui la respecte, le script rc.d sinon.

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

```sh
# /usr/local/etc/rc.d/garage.sh
GARAGE_CONFIG_FILE=/volume1/garage/garage.toml /volume1/garage/bin/garage server &
```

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

## 7. Sauvegarde minimale

Le nœud ne vaut que par son layout : `metadata_dir` contient `node_key` (identité du nœud, 600) et
`db.sqlite`. Sauvegarder au minimum `cluster_layout`, `node_key` et la config ; sans `node_key`, le
nœud change d'identité et doit être réinscrit au layout.
