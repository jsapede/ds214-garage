# Compilation croisée de Garage pour DS214 (ARMv7, glibc 2.26)

Objectif : produire un binaire `garage` **dynamique glibc, armv7**, qui démarre sur le noyau `3.2.101`
du DS214. Aucun binaire publié ne le fait (voir `README.md` §1).

Cible : `armv7-unknown-linux-gnueabihf`, glibc épinglée avec le suffixe zigbuild `.2.26`.
Hôte de build : n'importe quel x86_64 — 4 cœurs et ~2,5 Go de disque suffisent.

## 1. Outillage

```bash
# rustup minimal — télécharger le script, l'inspecter, l'exécuter (ne pas piper dans sh)
curl -sSfO https://sh.rustup.rs
sh rustup-init.sh -y --profile minimal --default-toolchain stable
. "$HOME/.cargo/env"
rustup target add armv7-unknown-linux-gnueabihf

# zig : fournit le linker et la glibc cible
mkdir -p /opt/zig && cd /opt/zig
curl -sSfLO https://ziglang.org/download/0.17.1/zig-x86_64-linux-0.17.1.tar.xz
tar xf zig-x86_64-linux-0.17.1.tar.xz --strip-components=1
ln -sf /opt/zig/zig /usr/local/bin/zig

# cargo-zigbuild + dépendance de build de Garage
cargo install --locked cargo-zigbuild
apt-get install -y protobuf-compiler
```

## 2. Build

```bash
git clone --depth 1 --branch v2.6.0 https://git.deuxfleurs.fr/Deuxfleurs/garage
cd garage
cargo zigbuild --release --target armv7-unknown-linux-gnueabihf.2.26
```

```
→ target/armv7-unknown-linux-gnueabihf/release/garage
```

Mesures sur un 4 cœurs : **9 min 57 s**, binaire `38 680 204` octets (LMDB).
Après le patch sqlite du §3 : rebuild incrémental **7 min 08 s**, `38 683 156` octets.

**Le suffixe `.2.26` est le point critique.** Il aligne la glibc liée sur celle du NAS (2.26). Sans lui
le binaire exige une glibc plus récente et meurt au chargement, avec une architecture pourtant correcte.

Pour suivre un build long sans se croire bloqué :

```bash
find target -name '*.rlib' | wc -l          # comparer à :
grep -c '^name = ' Cargo.lock
```

Vérification côté NAS, avant tout déploiement :

```bash
./garage --version
# garage git:v2.6.0 [features: bundled-libs, k2v, lmdb, metrics, sqlite]
```

Si cette commande sort la version, le binaire passe. Si elle panique sur `time.rs`, le build n'a pas
utilisé la bonne cible (ou la bonne glibc).

## 3. sqlite : patcher `parking_lot_core` (méthode générique)

Avec le binaire glibc, `db_engine = "sqlite"` panique encore :

```
panicked at parking_lot_core-0.10.0/src/thread_parker/linux.rs:207: futex wait failed with error 22
```

Mécanisme : le parker de threads tente `futex_time64`, et ne retombe sur l'appel 32 bits que si le
noyau répond `ENOSYS`. Ce noyau ARM répond **`EINVAL`** — le repli ne se déclenche donc jamais.
`r2d2_sqlite` tire `parking_lot` 0.13 → `parking_lot_core` 0.10. Le chemin LMDB ne fait pas d'attente
temporisée et n'est pas touché.

Correctif de deux caractères, sur une copie vendorée du crate :

```bash
SRC=$(ls -d "$HOME"/.cargo/registry/src/index.crates.io-*/parking_lot_core-0.10.0)
mkdir -p /opt/vendor-parking_lot_core
cp -r "$SRC"/. /opt/vendor-parking_lot_core/
chmod -R u+w /opt/vendor-parking_lot_core

perl -0pi -e 's/Err\(libc::ENOSYS\) => \{/Err(libc::ENOSYS) | Err(libc::EINVAL) => {/' \
    /opt/vendor-parking_lot_core/src/thread_parker/linux.rs
# vérifier le diff : la ligne doit désormais tester les deux errno
grep -n 'ENOSYS' /opt/vendor-parking_lot_core/src/thread_parker/linux.rs
```

Puis, à la fin du `Cargo.toml` du workspace Garage :

```toml
[patch.crates-io]
parking_lot_core = { path = "/opt/vendor-parking_lot_core" }
```

et rebuild :

```bash
cargo zigbuild --release --target armv7-unknown-linux-gnueabihf.2.26
```

Le binaire se présente alors comme `garage git:v2.6.0-modified` — le suffixe vient du patch, c'est
attendu et c'est le signe que la modification est bien compilée.

Sans patch : `db_engine = "lmdb"` démarre aussi, au prix de l'avertissement 32 bits de Garage
(`This is not recommended on 32-bit systems, database size will be limited`). LMDB reste un choix
valable pour un nœud de quorum qui ne stocke presque rien.

**Généralisation** : si une future version de Garage (ou une autre dépendance) panique de la même façon
sur `futex` ou `time.rs`, la démarche est toujours la même — lire le crate pour identifier la condition
de repli (`ENOSYS` seul), élargir à `EINVAL`, vendorer, patcher via `[patch.crates-io]`.

## 4. Après une montée de version

1. re-cloner au nouveau tag (`git clone --depth 1 --branch vX.Y.Z …`) ;
2. rejouer la même commande `cargo zigbuild` avec `.2.26` ;
3. re-appliquer le patch `parking_lot_core` **si** le crate n'a pas été corrigé en amont — vérifier
   d'abord dans `$SRC/src/thread_parker/linux.rs` si `EINVAL` est géré ;
4. `garage --version` sur le NAS, puis redémarrer le service.

Conserver `/opt/zig`, `~/.cargo`, `/opt/garage` (source + `target/`) et le crate vendoré : les rebuilds
tombent de ~10 min à ~7 min, et à quelques secondes si rien n'a bougé côté dépendances.

## 5. Alignement de version dans une grappe

Tous les nœuds d'une grappe Garage doivent parler la même version du protocole RPC. Un nœud compilé
ici (`v2.6.0-modified`) et un nœud issu du catalogue TrueNAS (`v2.6.0`) fonctionnent ensemble tant que
la version mineure est identique ; le suffixe `-modified` ne change pas le protocole, il signale
seulement un build local. Vérifier avec `garage status` (colonne `Version`) sur chaque nœud.
