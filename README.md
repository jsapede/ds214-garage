# Garage S3 sur un Synology DS214 (DSM 7.1, ARMv7, noyau 3.2)

Méthode complète et reproductible pour faire tourner [Garage](https://garagehq.deuxfleurs.fr)
(S3 distribué) sur un NAS Synology DS214, une machine de 2013 (Marvell Armada XP, 2 cœurs,
502 Mo de RAM, noyau `3.2.101`, glibc 2.26) sur laquelle **aucun binaire publié de Garage ne démarre**.

Le dépôt consigne trois choses :

1. le **verdict mesuré** : pourquoi les binaires officiels ne peuvent pas fonctionner ici ;
2. la **recette de compilation croisée** qui produit un binaire qui marche ;
3. le **déploiement** (config, unité systemd, adhésion à une grappe) et les pièges vérifiés.

Tout ce qui suit a été exécuté sur le matériel, pas déduit. Les chiffres sont des mesures.

La méthode a été développée **pour ce modèle précis**, sous DSM 7. Elle n'a pas été testée sur d'autres
NAS : la section [§6](#6-portée-au-delà-du-ds214--ce-qui-se-transpose) détaille ce qui se transpose tel
quel, ce qu'il faut recalculer, et ce qui reste propre à cette machine.

---

## 1. Le verdict : musl casse, glibc passe

Garage n'est publié en 32 bits ARM qu'en `armv6l-unknown-linux-musleabihf` (lien **statique musl**).
Huit versions testées, de v0.6.1 à v2.6.0 : **toutes** paniquent, dès `garage --version` pour les
anciennes, au démarrage pour les récentes.

```
thread 'main' panicked at library/std/src/sys/pal/unix/time.rs:101:68:
called `Result::unwrap()` on an `Err` value: Os { code: 22, kind: InvalidInput, message: "Invalid argument" }
```

Diagnostic :

- le noyau DSM du DS214 est un `3.2.101` sans les appels `clock_gettime64`
  (`sys_clock_gettime` présent dans `/proc/kallsyms`, aucun `*_time64`) ;
- la **glibc 2.26** du NAS interroge l'heure correctement (`python -c "import time; time.time()"` répond) ;
- seuls les binaires **musl statiques** échouent : leur repli interne transforme l'absence de
  `clock_gettime64` en `EINVAL`, et le déréférencement panique.

Conséquence : la seule voie est un binaire **dynamique glibc, ARMv7**, compilé contre une glibc
**≤ 2.26**, c'est-à-dire une compilation croisée. Aucune version officielle, aucune version
« portable » ne contourne ça.

Second obstacle, une fois le binaire glibc obtenu : `db_engine = "sqlite"` panique aussi, à cause du
crate `parking_lot_core` (futex `time64`, même cause racine, autre symptôme). Voir `BUILD.md` §3.

---

## 2. Ce que produit la méthode

État vérifié sur un DS214 réel (DSM 7.1.1-42962) :

```
$ garage --version
garage git:v2.6.0-modified [features: bundled-libs, k2v, lmdb, metrics, sqlite]

$ netstat -tln | grep :39
tcp  0.0.0.0:3900   LISTEN   garage     # API S3
tcp  0.0.0.0:3901   LISTEN   garage     # RPC entre nœuds
tcp  127.0.0.1:3903 LISTEN   garage     # admin / métriques

$ systemctl is-enabled garage ; systemctl is-active garage
enabled
active
```

Empreinte : binaire 37 Mo, répertoire applicatif 39 Mo, RAM du processus négligeable devant DSM.
Le nœud tourne comme **nœud de quorum** d'une grappe dont le stockage utile est ailleurs.

---

## 3. Démarrage rapide

```bash
# 1. sur un hôte x86_64 : produire le binaire (≈ 10 min)
git clone https://github.com/jsapede/ds214-garage && cd ds214-garage/build   # ou votre fork
./build.sh v2.6.0            # cf. BUILD.md §2 et §3 pour le détail

# 2. transférer (SFTP est désactivé sur DSM, scp échoue)
ssh admin@<nas> 'cat > /volume1/Transfert/garage-new' < target/.../release/garage

# 3. installer, en root sur le NAS
mkdir -p /volume1/garage/{bin,meta,data}
install -m 755 /volume1/Transfert/garage-new /volume1/garage/bin/garage
cp deploy/garage.toml.example /volume1/garage/garage.toml && chmod 600 /volume1/garage/garage.toml
install -m 755 deploy/garage.sh /usr/local/etc/rc.d/garage.sh
/usr/local/etc/rc.d/garage.sh start
```

`garage.toml` et `garage.sh` sont fournis dans `deploy/` avec des valeurs à remplacer
(`<IP_TAILNET>`, `rpc_secret`, tokens). Aucun secret n'est versionné ici, volontairement.

`garage.sh` remplace l'unité systemd sur le déploiement de référence : DSM réécrit parfois `/etc` lors
de ses mises à jour, alors que `/usr/local/etc` survit. Il gère `start`, `stop`, `restart`, `status`,
tient le journal en ajout et surveille le service (voir `deploy/README.md`, §7). `garage.service` reste
disponible dans `deploy/` pour un DSM qui respecte systemd.

---

## 4. Les cinq pièges qui coûtent une soirée

1. **Le suffixe de cible n'est pas cosmétique.** `--target armv7-unknown-linux-gnueabihf` seul produit
   un binaire qui réclame une glibc récente. Il faut `armv7-unknown-linux-gnueabihf.2.26`.
2. **SFTP est désactivé sur DSM.** `scp` échoue (`subsystem request failed on channel 0`) ; passer par
   `ssh nas 'cat > fichier' < fichier`.
3. **Tailscale tourne en userspace sans tun.** Le paquet DSM lance `tailscaled` sans
   `CAP_NET_ADMIN`, et ce modèle n'expose pas `/dev/net/tun` : le démon tombe en userspace, les
   connexions entrantes passent, les sortantes vers 100.64.x non. Garage a besoin des deux sens, donc
   le nœud accepte le RPC puis échoue à rappeler ses pairs (`?` / `N/A` chez les autres), et la CLI
   sort un `connect to …:3901 timed out` trompeur alors que le service écoute. Correctif : charger
   `tun.ko`, créer `/dev/net/tun`, relancer `tailscaled` en root (scripts `rc.d`, pas d'édition du
   paquet). `GARAGE_RPC_PUBLIC_ADDR` n'a aucun effet en v2.6.0 ; le repli de diagnostic reste une
   copie locale de la config sur `127.0.0.1`.
4. **`systemctl enable --now` n'existe pas** sur le systemd de DSM : deux commandes séparées.
5. **Un nœud déclaré dans le layout mais arrêté casse les écritures de toute la grappe.** Ne l'activer
   au boot qu'une fois l'adhésion faite.

Détail et sorties réelles : `deploy/README.md` et les commentaires dans les fichiers de `deploy/`.

---

## 5. Ce que cette méthode ne résout pas

- **512 Mo de RAM** : Garage tient, mais il partage la machine avec DSM. Ce n'est pas un nœud de
  stockage principal, c'est un votant.
- **Un seul nœud = aucune redondance.** `replication_factor > 1` sans les autres nœuds ne protège de
  rien et fait échouer les écritures.
- **Le noyau 3.2 restera un plafond.** Chaque nouvelle dépendance Rust qui utilise `futex_time64` ou
  `clock_gettime64` devra être patchée de la même façon (voir `BUILD.md` §3 pour la méthode générique).

---

## 6. Portée au-delà du DS214 : ce qui se transpose

La méthode porte sur deux briques liées, sur un SoC précis : **Garage** (binaire S3 compilé pour la
machine) et le **tailnet** (le nœud doit joindre et être joint par ses pairs). L'ancrage matériel est un
**Marvell Armada XP** : `armv7l`, FPU matérielle, noyau `3.2.101`, glibc `2.26`, DSM 7.1.1.

Ce qui se transpose presque tel quel, sur un appareil de la même famille (autre Armada XP sous DSM 7,
même noyau 3.x et même glibc) :

- la **recette de build** et le suffixe `armv7-unknown-linux-gnueabihf.2.26` ;
- le **patch `parking_lot_core`** (repli `ENOSYS` élargi à `EINVAL`) : il vise le noyau, pas le modèle ;
- les **pièges DSM**, qui sont ceux de l'OS et non du matériel : SFTP coupé, `systemctl enable --now`
  absent, `/usr/local/etc` qui survit aux mises à jour alors que la partition système ne survit pas,
  `tailscaled` lancé sans `CAP_NET_ADMIN` faute de `/dev/net/tun` (donc tailnet en userspace, entrant OK,
  sortant KO, ce qui est fatal au RPC Garage).

Ce qu'il faut **recalculer** avant de réutiliser la recette, en trois commandes sur la cible :

```sh
uname -m                                  # armv7l / aarch64 / x86_64 → choisit le triple
getconf GNU_LIBC_VERSION                  # → fixe le suffixe .2.xx de cargo-zigbuild
grep -c '_time64' /proc/kallsyms          # 0 = noyau ancien, la cause racine est présente
```

- **Autre architecture** : `aarch64` (ARMv8) n'a pas ce problème de `time64` sur un noyau ≥ 4.x, et les
  binaires officiels y fonctionnent souvent sans compilation ; `x86_64` DSM n'a pas besoin de build
  croisé du tout. Dans ces cas seul le volet **tailnet** reste utile.
- **Autre version de glibc** : le suffixe change (`.2.28`, `.2.31`…). Un suffixe trop bas ne casse rien,
  un suffixe trop haut produit un binaire qui meurt au chargement : rester **≤** la glibc de la cible.
- **Chemins et modules** : `metadata_dir`/`data_dir` suivent les volumes du modèle (`/volume1`,
  `/volume2`…), et le module tun n'a pas forcément le même nom ni le même emplacement.

Ce qui **ne se transpose pas** : les chiffres de ce dépôt (512 Mo de RAM, 37 Mo de binaire, capacités du
`/volume1`) et le rôle recommandé du nœud, un votant de quorum et non un nœud de stockage principal.

**Limite assumée** : rien de tout cela n'a été mesuré sur un autre modèle que le DS214. La recette est
écrite pour être rejouée et vérifiée étape par étape (`garage --version` avant tout déploiement), pas
pour être supposée acquise ailleurs.

---

## Arborescence

```
BUILD.md                  recette de compilation croisée + patch sqlite (le cœur du dépôt)
build/build.sh            script de build reproductible
deploy/garage.toml.example
deploy/garage.sh          service DSM : start/stop/restart/status, watchdog, journal
deploy/garage.service     unité systemd, pour un DSM qui la respecte
deploy/README.md          installation sur le NAS, adhésion à la grappe, pièges, supervision
```

## Secrets

Aucun secret n'est versionné ici : `deploy/garage.toml.example` ne contient que des placeholders
(`<RPC_SECRET>`, `<ADMIN_TOKEN>`, `<METRICS_TOKEN>`, `<IP_TAILNET>`). Générer les vraies valeurs sur la
machine cible avec `openssl rand`, les garder en `chmod 600`, et ne jamais les committer.

## Licence

Ce dépôt est distribué sous GNU GPL v3 (texte intégral dans `LICENSE`), copyright 2026 Jimmy Sapede.
Vous pouvez le reprendre, le modifier et le redistribuer à condition de conserver la même licence.
Garage, lui, reste sous sa propre licence (AGPL-3.0, Deuxfleurs).

## Références

- Garage, documentation : <https://garagehq.deuxfleurs.fr/documentation/quick-start/>
- Releases (pas d'armv7) : <https://garagehq.deuxfleurs.fr/download/>
- `cargo-zigbuild` : <https://github.com/rust-cross/cargo-zigbuild>
- Synology DSM 7.1, guide utilisateur (indexation, SMB, planificateur de tâches)
