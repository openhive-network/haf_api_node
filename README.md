# Using docker compose to install and maintain a HAF server and HAF apps

## System Requirements

We assume the base system will be running at least Ubuntu 22.04 (jammy).  Everything will likely work with later versions of Ubuntu. IMPORTANT UPDATE: experiments have shown 20% better API performance when running U23.10, so this latter version is recommended over Ubuntu 22 as a hosting OS.

For a mainnet API node, we recommend:

- at least 32GB of memory.  If you have 64GB, it will improve the time it takes to sync from scratch, but
  it should make less of a difference if you're starting from a mostly-synced HAF node (i.e.,
  restoring a recent ZFS snapshot) (TODO: quantify this?)
- 4TB of NVMe storage
  - Hive block log & shared memory: 500GB
  - Base HAF database: 3.5T (before 2x lz4 compression)
  - Hivemind database: 0.65T (before 2x lz4 compression)
  - base HAF + Hivemind:  2.14T (compressed)
  - HAF Block Explorer: xxx

## Install prerequisites

### Install ZFS support

We strongly recommend running your HAF instance on a ZFS filesystem, and this documentation assumes
you will be running ZFS.  Its compression and snapshot features are particularly useful when running a HAF node.

We intend to publish ZFS snapshots of fully-synced HAF nodes that can downloaded to get a HAF node
up & running quickly, avoiding multi-day replay times.

```bash
sudo apt install zfsutils-linux
```

### Install Docker

Install the latest docker.  If you're running Ubuntu 22.04, the version provided by the
native docker.io package is too old to work with the compose scripts.  Install the latest
version from docker.com, following the instructions here:

  [https://docs.docker.com/engine/install/ubuntu/]([https://docs.docker.com/engine/install/ubuntu/)

Which are:

```bash
sudo apt-get update
sudo apt-get install ca-certificates curl gnupg
sudo install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg | sudo gpg --dearmor -o /etc/apt/keyrings/docker.gpg
sudo chmod a+r /etc/apt/keyrings/docker.gpg
echo \
  "deb [arch="$(dpkg --print-architecture)" signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu \
  "$(. /etc/os-release && echo "$VERSION_CODENAME")" stable" | \
  sudo tee /etc/apt/sources.list.d/docker.list > /dev/null
sudo apt-get update

sudo apt-get install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
```

### Create a ZFS pool

Create your ZFS pool if necessary.  HAF requires at least 4TB of space, and 2TB NVMe drives are
readily available, so we typically construct a pool striping data across several 2TB drives.
If you have three or four drives, you will get somewhat better read/write performance, and
the extra space can come in handy.

To create a pool named "haf-pool" using the first two NVMe drives in your system,
use a command like:

```bash
sudo zpool create haf-pool /dev/nvme0n1 /dev/nvme1n1
```

If you name your ZFS pool something else, configure the name in the environment file,
as described in the next section.

Note: By default, ZFS tries to detect your disk's actual sector size, but it often gets it wrong
for modern NVMe drives, which will degrade performance due to having to write the same sector multiple
times.  If you don't know the actual sector size, we recommend forcing the sector size to 8k by
specifying setting ashift=13 (e.g., `zfs create -o ashift=13 haf-pool /dev....`)

### Configure your environment

Make a copy of the file `.env.example` and customize it for your system.  This file contains
configurable paramters for things like

- directories
- versions of hived, HAF, and associated tools

The `docker compose` command will automatically read the file named `.env`.  If you want to
keep multiple configurations, you can give your environment files different names like
`.env.dev` and `.env.prod`, then explicitly specify the filename when running `docker compose`:
`docker compose --env-file=.env.dev ...`

### Set up ZFS filesystems

The HAF installation is spread across multiple ZFS datasets, which allows us to set different
ZFS options for different portions of the data. We recommend that most nodes keep the default
datasets in order to enable easy sharing of snapshots.

#### Initializing from scratch

If you're starting from scratch, after you've created your zpool and configured its name in the .env file
as described above, run:

```bash
sudo ./create_zfs_datasets.sh
```

to create and mount the datasets.

By default, the dataset holding most of the database storage uses zfs compression. The dataset for
the blockchain data directory (which holds the block_log for hived and the shared_memory.bin file)
is not compressed because hived directly manages compression of the block_log file.

If you have a LOT of nvme storage (e.g. 6TB+), you can get better API performance at the cost of disk
storage by disabling ZFS compression on the database dataset, but for most nodes this isn't recommended.

The datasets and their properties (`compression`, `atime`, `canmount`) are listed in
`zfs_dataset_layout.sh`, which `create_zfs_datasets.sh` creates them from. To change the layout,
edit that file.

##### Checking dataset properties

Datasets moved with a plain `zfs send | zfs recv` (without `-p`) lose those properties and inherit
the pool defaults instead. For example, `shared_memory` and `pgdata` end up compressed, or
`haf_db_store` ends up mountable and mounted. When the data directory is a ZFS dataset,
`repair_permissions.sh` (below) compares each dataset with `zfs_dataset_layout.sh` after repairing
ownership. For each difference it prints the dataset, the actual and expected value, and the
`zfs set` that fixes it. It also reports a missing dataset, and a dataset whose mount state
contradicts its `canmount`, which is what an interrupted receive leaves behind. The optional
`hivesense` datasets are not reported when they are absent. `compression=on` counts as `lz4`.
A compliant datadir gets a one-line confirmation. Data directories that are not on ZFS are not
checked, and no `zfs` command runs for them.

By default the check only warns and changes nothing. That's because the script runs from
`create_directories.sh` and `assisted_startup.sh` and on live stacks. Warnings do not change the
exit status. To apply the fixes that are safe on a live datadir, run:
```
sudo ./repair_permissions.sh --fix-zfs
```
This sets `compression` and `atime`. It also sets `canmount=off` on a dataset that is not mounted.
It does not change `canmount` on a mounted dataset, because that needs the dataset unmounted.
Instead it prints the steps to do by hand with the stack stopped: unmount its children leaf-first,
unmount the dataset, `zfs set canmount=off`, then remount the children parent-first. A
`compression` change only affects data written after the change. A `zfs set` that fails makes the
script exit non-zero.

##### Non-ZFS users

If you're not using ZFS, you can run:
```
sudo ./create_directories.sh
```
to create the directory structure on a pre-existing filesystem.

##### File Ownership

The docker containers require different directories to have specific user/group ownership.  The
create_zfs_datasets/create_directories scripts automatically set ownership correctly, and you may
never have a problem.  But if you start getting permission errors, there's a 
```
sudo ./repair_permissions.sh
```
script that will try to restore file ownership to what our stack expects.

#### Speeding up the initial sync

Following the instructions above will get you a working HAF node, but there are some things you can
do to speed up the initial sync.

###### Replaying

If you already have a recent block_log file (e.g., you're already running another instance of hived
somewhere else on your local network), you can copy the block_log and block_log.artifacts files
from that node into your /haf-pool/haf-datadir/blockchain directory.  After copying the files,
make sure the ownership is set to the same owner as the /haf-pool/haf-datadir/blockchain directory
so hived can read/write them: `chown 1000:100 block_log block_log.artifacts`

Before brining up the haf service, you will also need to add the `--replay-blockchain` argument to
hived to tell it you want to replay.  Edit the `.env` file's `ARGUMENTS` line like so:

```bash
ARGUMENTS="--replay-blockchain"
```

Once the replay has finished, you can revert the `ARGUMENTS` line to the empty string

###### Early app start: syncing the apps while hived replays

By default the HAF apps don't start until HAF is fully up (hived's API answers), so on a fresh
replay the apps' own massive syncs only begin after hived's replay and HAF's index restore have
finished.  Early app start lets them overlap.  It is **off by default**; to turn it on, add the
early-app-start compose file to `COMPOSE_FILE` in your `.env`:

```bash
COMPOSE_FILE=compose.yml:early-app-start/compose.early-app-start.yml
```

(append it if you already set `COMPOSE_FILE`, e.g. for postgres-public).  With it on:

- hived runs with `--psql-massive-index-policy=keep-monotonic`: during a massive sync (a replay, or
  the initial sync from the p2p network) HAF keeps the indexes the apps' block processing reads and
  defers only the others, so apps can process blocks while hived is still replaying.
- a one-shot `haf-db-ready` service waits until the HAF database is ready (PostgreSQL accepts
  connections, the HAF extension is installed, the events queue has been written, hived is
  connected and has written the operation types), or until hived's API answers, whichever comes
  first.
- the install and block-processing services of hafah, hivemind, reputation tracker, balance
  tracker, HAF block explorer, NFT tracker, l2_framework, haf_stats and hivesense start once `haf-db-ready` has finished,
  instead of waiting for hived's API.  Each app then waits inside its own container until HAF
  reports that it is ready for block processing.
- nothing else changes: the API servers (PostgREST, rewriters), haproxy, drone, uninstall services,
  hivesense-sync and the apps that don't support early block processing yet (haf_fyp,
  proxy_whitelist, HafSQL, and the lite apps lite_account, lite_posts and lite_social) still wait
  for HAF to be fully up.

It needs a HAF version that has the `psql-massive-index-policy` option (older hived refuses to
start with `unrecognised option`) and app versions that wait for HAF's block-processing readiness
rather than full readiness to gain anything: an app that predates that waits inside its
block-processing container until HAF is fully up, as it does without early start.  For l2_framework
that means an `l2-framework` image that opts the `l2` context into early block processing
(l2_framework#12): an older image installs fine but its block processing waits for HAF to be fully
up inside `hive.app_next_iteration`.  For haf_stats it means a `haf_stats` image that opts the
`haf_stats` context into early block processing (haf_stats#152); an older image installs fine but
waits for HAF to be fully up inside its block-processing container.  On the hivemind content source
haf_stats still gets only as far as hivemind has synced.  The block-processing healthchecks' start periods (48h, 72h for
hivemind) count from the container's start, which is now the start of the replay.

###### Massive-sync pacing: keeping the heavy apps with hived

With massive-sync pacing, hived pauses its replay whenever it gets more than a set number of
blocks (the max lead) ahead of a registered HAF app that is still in massive sync, so the
heavy apps keep up with hived instead of each finishing its own catch-up long after the replay.
It matters when the apps sync while hived replays, i.e. with early app start.

A HAF app is paced only once its context is registered with
`hive.app_set_massive_sync_pacing`.  The stack does that by default: the `haf-massive-sync-pacing`
service (profile `core`) registers each listed context as soon as its install creates it, and
registers it again after a reinstall, which creates a new context.  Its log names each context
it registers:

```bash
docker compose logs haf-massive-sync-pacing
```

It is configured in `.env`:

```bash
HAF_MASSIVE_SYNC_PACING=on            # off: clear the listed contexts' registrations
HAF_MASSIVE_SYNC_PACING_LEAD=100000   # default max lead, in blocks
HAF_MASSIVE_SYNC_PACING_CONTEXTS=haf_stats,hafbe_app,hafbe_bal,btracker_app,reptracker_app,hivemind_app
HAF_MASSIVE_SYNC_PACING_INTERVAL=15   # seconds between checks for new contexts
```

An entry of `HAF_MASSIVE_SYNC_PACING_CONTEXTS` may carry its own max lead as `context:lead`, which
wins over `HAF_MASSIVE_SYNC_PACING_LEAD`: with `haf_stats:2000000,hivemind_app`, haf_stats is
registered at 2,000,000 blocks and hivemind at the default lead.  A listed context whose app isn't
running is never created, and is not waited for.

A context with more than one massive stage, like hivemind's (it restores its indexes in
`MASSIVE_WITH_INDEXES` near the head), is registered only on a HAF whose hived does not pace a context
that processes no blocks (haf#589: the `processing_blocks` column of `hive.massive_sync_contexts()`).
An older hived would hold the whole replay for that context until its max pause, so on such a HAF the
service logs that it is not registering it, and registers the others.

hived's own pacing options can be set in `.env` too.  Each is empty by default and passed to hived
only when set, because hived refuses to start on an option it does not know:

| `.env` | hived option | needs |
|---|---|---|
| `HAF_MASSIVE_SYNC_PACING_MAX_PAUSE` | `psql-massive-sync-pacing-max-pause` | HAF develop newer than 1.28.8 |
| `HAF_MASSIVE_SYNC_PACING_RELEASE_DISTANCE` | `psql-massive-sync-pacing-release-distance` | HAF develop newer than 1.28.8 |
| `HAF_MASSIVE_SYNC_PACING_DENSE_OPS_PER_BLOCK` | `psql-massive-sync-pacing-dense-ops-per-block` | HAF develop newer than 1.28.8 |
| `HAF_MASSIVE_SYNC_PACING_MODE` | `psql-massive-sync-pacing-mode` (`head`, `spread`, `slack`) | haf#599 (haf `aidev/integration`) |

They take effect when the `haf` container is recreated (`docker compose up -d haf`).

To turn pacing off, use either of:

- `HAF_MASSIVE_SYNC_PACING=off`, then recreate the service (`docker compose up -d haf-massive-sync-pacing`).
  It clears the registration of each listed context that exists (`hive.app_clear_massive_sync_pacing`),
  logs each, and exits unless it still switches the PostgreSQL settings (see below); hived ends a pause it is in at its next reading.  It works mid-replay.  By hand,
  as `haf_admin`: `SELECT hive.app_clear_massive_sync_pacing('hivemind_app');`
- hived's `--psql-massive-sync-pacing=false`, which makes hived ignore every registration (add it to
  `ARGUMENTS` and recreate the `haf` container, which restarts hived).

`hive.app_set_massive_sync_pacing` is newer than HAF 1.28.8.  On a HAF without it the service
logs that pacing is unavailable and registers nothing; the stack runs as it would without pacing.

###### Massive-sync PostgreSQL settings: keeping the backends from writing dirty pages

During a massive sync the apps dirty the shared buffers faster than PostgreSQL's background
writer, at its live settings, cleans them, so the apps' own backends end up writing dirty pages
out before they can reuse a buffer (`IO:DataFileWrite` waits on app sessions).  The
`haf-massive-sync-pacing` service therefore switches the background writer and checkpoint settings,
and the number of I/O workers, for the sync: while HAF is not live, or any context of `HAF_MASSIVE_SYNC_PACING_CONTEXTS` that exists
is not in its `live` stage, it sets the massive-sync values with `ALTER SYSTEM` and reloads the
configuration (no restart: every one is reloadable).  `postgresql.auto.conf` is read after
`haf_postgresql_conf.d`, so it wins while they are set.  Once HAF and every such context are live it
resets them (`ALTER SYSTEM RESET`) and reloads, so `pgtune.conf`'s values apply again.  If an app
falls back into massive sync, the values are set again.  Each switch is logged with the values
(`docker compose logs haf-massive-sync-pacing`).

| `.env` | parameter | massive sync (default) | live (`pgtune.conf` / PostgreSQL) |
|---|---|---|---|
| `HAF_MASSIVE_SYNC_PG_BGWRITER_DELAY` | `bgwriter_delay` | `10ms` | `200ms` |
| `HAF_MASSIVE_SYNC_PG_BGWRITER_LRU_MAXPAGES` | `bgwriter_lru_maxpages` | `10000` | `7000` |
| `HAF_MASSIVE_SYNC_PG_BGWRITER_LRU_MULTIPLIER` | `bgwriter_lru_multiplier` | `10` | `2` |
| `HAF_MASSIVE_SYNC_PG_MAX_WAL_SIZE` | `max_wal_size` | `64GB` | `24GB` |
| `HAF_MASSIVE_SYNC_PG_CHECKPOINT_TIMEOUT` | `checkpoint_timeout` | empty | `60min` |
| `HAF_MASSIVE_SYNC_PG_CHECKPOINT_COMPLETION_TARGET` | `checkpoint_completion_target` | empty | `0.9` |
| `HAF_MASSIVE_SYNC_PG_IO_WORKERS` | `io_workers` | `12` | `3` |

The defaults are chosen by reasoning and still have to be confirmed on a replay: the background
writer runs a round every 10ms (PostgreSQL's minimum) instead of every 200ms and aims to clean ten
times (the maximum) the buffers the backends recently allocated, with a cap per round that, at 100
rounds a second, is far above what the disks can write; it only writes buffers that are about to be
evicted anyway, so the extra writes are few.  A larger `max_wal_size` spaces out the checkpoints
the WAL volume of a replay requests, at the cost of more WAL on disk and a longer crash recovery.
`checkpoint_timeout` and `checkpoint_completion_target` already sit at long, spread values, so they
are left alone unless set.  `backend_flush_after` and the `wal_writer_*` settings are not switched:
the first makes the backends that still write wait for the writeback, the others concern WAL writes,
not data pages.  `io_workers` (1 to 32) only matters with `io_method=worker`, PostgreSQL 18's
default: the index builds of a massive sync, such as `hafd.operations`', wait on heap reads, which
the I/O workers serve, and one such scan ran 13% faster with 12 workers than with 3 (haf's
`src/hive_fork_manager/Readme.md`, index phase).  With another `io_method` the value is harmless, and PostgreSQL 17, which has no
`io_workers`, leaves it out of the switch (the log says so).
Its live value is PostgreSQL's default unless `pgtune.conf` sets it.  A variable set but empty (`HAF_MASSIVE_SYNC_PG_MAX_WAL_SIZE=`) keeps its parameter
at the live value.  `scripts/replay_metrics_collector.sh` records the relation writes per backend type
(`pg_stat_io`), the background writer and the checkpoints, and `scripts/replay_metrics_report.sh`
shows the share of writes the client backends did, to see the effect.

`HAF_MASSIVE_SYNC_PG_SETTINGS=off` sets nothing.  The service treats these parameters in
`postgresql.auto.conf` as its own: with `off`, and on a start against a live node, it resets any of
them it finds there (left behind when the service was stopped mid-sync), so set a permanent value for
one of them in `haf_postgresql_conf.d`, not with `ALTER SYSTEM`.  Switching needs `haf_admin` to be a
superuser; a failed switch is logged and retried every `HAF_MASSIVE_SYNC_PACING_INTERVAL` seconds.

###### Reducing Writebacks

You can tune your system to reduce how often the kernel flushes dirty pages to disk.  This
will result in far fewer disk writes during sync.  This reduces wear on your drives, and
significantly improves performance, giving you performance almost as good as putting hived's
shared memory file on a ramdisk, without the hassle of creating and destroying the ramdisk
and copying the file off after the sync.

Note that unlike using a ramdisk, this changes global settings that will effect your whole
machine.  Most of the benefit comes from preventing the OS from flushing hived's shared
memory file when it's being heavily written to during sync.  After hived is in sync, you
can restore the original settings with little loss in performance while the rest of the apps
sync.

There's a script `reduce_writebacks.sh` that will change your kernel parameters to the
suggested values.  Run:

```
sudo ./reduce_writebacks.sh
```

It sets only the `vm.dirty_*` writeback parameters (and `vm.swappiness`, `vm.min_free_kbytes`); its
12GB `vm.dirty_bytes` is the dirty-page reserve of the memory plan. The ZFS ARC limit beside them is
`memory_plan.sh`'s (see [ZFS ARC limit](#zfs-arc-limit)); `assisted_startup.sh` applies both for
the sync. `sudo ./reduce_writebacks.sh --dry-run` prints the values without applying them.

After sync, you can restore the original values with:
```
sudo ./reduce_writebacks.sh --restore
```

`--restore` leaves `zfs_arc_max` alone. `--zfs-only [--persist]`, which used to set the ARC limit,
is a deprecated alias of `memory_plan.sh --apply --arc-only [--persist]` (`--zfs-only --dry-run`
shows the plan), and `--no-zfs` no longer has an effect.

###### Shared Memory on Ramdisk

If you have enough spare memory on your system, you can speed up the initial replay by placing the
`shared_memory.bin` file on a ramdisk.

The current default shared memory filesize is approximately 6G, so allowing for a little extra room,
this will only work if you have 8G free.  (that's in addition to the memory you expect to be used by
hived and HAF's integrated PostgreSQL instance).

If you have a 64GB system, ensure you have a big enough swapfile (32GB is recommended
and 8GB is known to not be sufficient) to handle peak memory usage needs during the replay.
Peak memory usage currently occurs when haf table indexes are being built during the final
stage of replay.

To do this, first create a ramdisk:

```bash
sudo mkdir /mnt/haf_shared_mem

# then
sudo mount -t tmpfs -o size=8g,huge=within_size tmpfs /mnt/haf_shared_mem
# - or, if your kernel rejects huge= (no tmpfs transparent huge page support) -
sudo mount -t tmpfs -o size=8g tmpfs /mnt/haf_shared_mem
# - or -
sudo mount -t ramfs ramfs /mnt/haf_shared_mem

# then
sudo chown 1000:100 /mnt/haf_shared_mem
```

`huge=within_size` backs the shared memory file with 2 MB transparent huge pages instead of
4 KB pages.  hived accesses its state file randomly, so the larger pages greatly reduce TLB misses:
a hived-only replay of mainnet blocks 1-18M took 2757s instead of 3375s (about 18% less), with
the gain growing as the state grows.  `within_size` only allocates huge pages inside the file's
size, so the ramdisk needs no extra room.  The mount option is ignored if
`/sys/kernel/mm/transparent_hugepage/shmem_enabled` is `deny`; you can confirm huge pages are in
use by watching `ShmemHugePages` grow in `/proc/meminfo` during the replay.  `assisted_startup.sh`
mounts its ramdisk this way, and falls back to a plain tmpfs (with a warning) if the kernel
rejects `huge=`.

Then, edit your `.env` file to tell it where to put the shared memory file:

```bash
HAF_SHM_DIRECTORY="/mnt/haf_shared_mem"
```

Now, when you resync / replay, your shared memory file will actually be in memory.  

####### Moving Shared Memory back to disk
Once your replay is finished, we suggest moving the shared_memory.bin file back to NVMe storage,
because:

- it doesn't make much performance difference once hived is in sync
- you'll be able to have your zfs snapshots include your shared memory file
- you won't be forced to replay if the power goes out

To do this:

- take down the stack (`docker compose down`).
- copy the shared memory: `sudo cp /mnt/haf_shared_mem/shared_memory.bin /haf-pool/haf-datadir/blockchain`
- destroy the ramdisk: `sudo umount /mnt/haf_shared_mem`
- update the `.env` file's location: `HAF_SHM_DIRECTORY="${TOP_LEVEL_DATASET_MOUNTPOINT}/blockchain"`
- bring the stack back up (`docker compose up -d`)

#### Initializing from a snapshot

If you're starting with one of our snapshots, the process of restoring the snapshots will create the correct
datasets with the correct options set.

First, download the snapshot file from: TODO: [http://xxxxxx](http://xxxxxx)

Since these snapshots are huge, it's best to download the snapshot file to a different disk (a magnetic
HDD will be fine for this) that has enough free space for the snapshot first, then restore it to the ZFS pool.
This lets you easily resume the download if your transfer is interrupted.  If you download directly to
the ZFS pool, any interruption would require you to start the download from the beginning.

```bash
wget -c https://whatever.net/snapshot_filename
```

If the transfer gets interrupted, run the same command again to resume.

Then, to restore the snapshot, run:

```bash
sudo zfs recv -d -v haf-pool < snapshot_filename
```

### Launch procedure

---

start/stop HAF instance based on profiles enabled in your `.env` file

```bash
docker compose up -d

docker compose logs -f hivemind-block-processing # tail the hivemind sync logs to the console
docker compose down hivemind-block-processing # shut down just the hivemind sync process
docker compose up -d hivemind-block-processing # bring hivemind sync process back up

docker compose down # shut down all containers
```

This will start or stop all services selected by the profiles you have
enabled in the `.env` file's `COMPOSE_PROFILES` variable.

Currently available profiles are:

- `core`: the minimal HAF system of a database and hived
- `admin`: useful tools for administrating HAF: pgadmin, pghero
- `apps`: core HAF apps: hivemind, HAfAH, haf-block-explorer
- `servers`: services for routing/caching API calls: haproxy, drone, varnish

The front-end services (caddy, haproxy, haproxy-healthchecks, varnish, drone,
pgbouncer) use `restart: unless-stopped`: if one of them exits — for example
haproxy after its worker process crashes — Docker starts it again, and it also
comes back when the Docker daemon or host restarts. A service you stop yourself
with `docker compose stop` stays stopped.

To change drone's settings on one node without editing the tracked
`drone/config.yaml`, put the entries you want to change in
`drone/config.local.yaml` (ignored by git). drone merges it over
`drone/config.yaml` when it starts: mappings such as `ttls:` are merged key by
key, and any other value replaces the default. For example, to cache
`bridge.get_ranked_posts` for 6 seconds instead of the default:

```yaml
ttls:
  bridge.get_ranked_posts: 6
```

Apply it with `docker compose up -d --force-recreate drone`; the drone log then
shows `Merged local config from config.local.yaml`. Without the file drone uses
`drone/config.yaml` alone. A YAML error in `drone/config.local.yaml` stops drone
from starting, so check `docker compose logs drone` after editing it.

haproxy reaches the haproxy-healthchecks agents through a loopback relay
(`listen haproxy-healthchecks-agents` in `haproxy/30-proxies.cfg`) that re-resolves
the container's address, so `docker compose up -d haproxy-healthchecks` can recreate
it without restarting haproxy. If you replace `30-proxies.cfg` with your own copy,
keep that section and the `agent-addr 127.0.0.1 agent-port 270NN` form.
`ci/scripts/test-haproxy-agent-recreate.sh` checks this against a throwaway docker
network (it needs a docker daemon; CI does not run it).

Each app's PostgREST rewriter (the `*-postgrest-rewriter` services) is nginx with
a `proxy_pass` to its PostgREST service by name and no `resolver`, so it looks up
that container's address once, when it starts. Its `depends_on` on the PostgREST
service therefore carries `restart: true`: whenever compose recreates or restarts
the PostgREST container (`docker compose up -d` after an image or environment
change, `docker compose restart <app>-postgrest`), it restarts the rewriter too,
which then resolves the new address. Without this, a rewriter keeps the old
address, and once Docker hands it to another app's container, it serves that
app's API with HTTP 200. This needs Docker Compose 2.17 or later (the stack
already needs 2.24.7). It does not cover Docker restarting a crashed PostgREST
container on its own (`restart: on-failure`), but that keeps the container and,
normally, its address. If you add a rewriter in a local override, give it the same
`restart: true`. `ci/scripts/test-postgrest-rewriter-recreate.sh` swaps the
addresses of two PostgREST containers with `up -d` and checks each rewriter's
answer by its OpenAPI title (it needs a docker daemon; CI does not run it).

PostgREST reads the endpoint functions into its schema cache when it starts. It
cannot pick up `NOTIFY pgrst, 'reload schema'`, because it reaches PostgreSQL
through transaction-mode pgbouncer, where LISTEN does not work, and PostgREST has
no separate connection URI for its listener. So each `*-postgrest` service's
`depends_on` on its app's install carries `restart: true`. When `docker compose
up -d` recreates the install (after an image or environment change), compose
restarts the PostgREST once the install completes, and it loads the new endpoint
signatures. Compose restarts only the direct dependents of a recreated service,
so the PostgREST restart does not pass on to the rewriter. Each rewriter
therefore depends on the same install(s) with `restart: true` too. It restarts
after its PostgREST is healthy again and resolves the PostgREST's new address. A
plain `up -d` that reruns an unchanged install restarts neither service. This
does not cover endpoint functions changed later, outside an install, such as by
an app's block processing on start. In that case, reload the cache by hand with
`docker compose kill -s SIGUSR1 <app>-postgrest`.
`ci/scripts/test-postgrest-install-reload.sh` runs hafah's install, PostgREST
and rewriter with a stub install that adds a parameter to an endpoint function
in its second version. It checks that the new parameter works through the
rewriter right after the upgraded install, that a plain rerun restarts nothing,
and that every app in the stack has these dependencies (it needs a docker
daemon; CI does not run it).

The rewriters' nginx opens a new connection to its PostgREST for every request
(no upstream keepalive), and each closed connection keeps its local port in
TIME_WAIT for 60 seconds. With Docker's default `ip_local_port_range`
(32768-60999) a rewriter runs out of ports at roughly 470 requests per second and
answers HTTP 502, logging `connect() ... failed (99: Address not available)`. So
every `*-postgrest-rewriter` service sets `sysctls` `net.ipv4.ip_local_port_range:
"1024 65535"` and `net.ipv4.tcp_tw_reuse: "1"`, which roughly double its ports and
let it reuse ports in TIME_WAIT. Both are per network namespace (they change
nothing on the host) and need no privileges, and a small node never notices them.
They stay useful until the rewriter images keep upstream connections alive. To
use other values, set either key under the rewriter's `sysctls` in
`compose.override.yml`; compose merges the mapping key by key, so yours wins. A
rewriter recreated with `docker compose up -d` picks them up; check with `docker
exec <rewriter> cat /proc/sys/net/ipv4/ip_local_port_range
/proc/sys/net/ipv4/tcp_tw_reuse`.

### PostgreSQL connection limit

`connections.conf` sets PostgreSQL's `max_connections` to 300 and documents the
budget behind it: the connections each service of the full profile set holds at
steady state and at peaks (installs, hivemind's post-sync index builds and
vacuums, hived's replay writers). pgbouncer takes 150 of them, steady and at
peak (`PGBOUNCER_MAX_DB_CONNECTIONS`, a hard cap), next to 36 direct connections
steady and 83 at peak: a documented peak of 233, 78% of `max_connections`. The
stock HAF image allows 100, which a full stack exhausts during hivemind's
finalization.

Every PostgREST pool reaches PostgreSQL through pgbouncer. The stock pools
(hivemind 60, hafah 48, the other apps 6 or 8) total 140 for
`COMPOSE_PROFILES="core,admin,servers,apps"`, so they all fit under pgbouncer's
150 and run full at once; pgbouncer's `default_pool_size` (64) holds the
largest of them. These sizes give a cold node (ZFS ARC and shared buffers
empty after a restart) the headroom to serve heavy load without queueing every
app behind pgbouncer; they were measured on one host, so verify them under a
cold start on other hardware. A deployment that runs two lanes (two PostgRESTs
per app over one pgbouncer) splits these totals between the lanes, e.g.
hivemind 30+30 and hafah 24+24. `sudo ./memory_plan.sh` (without `--apply` it
changes nothing) warns when `PGBOUNCER_DEFAULT_POOL_SIZE` is below the largest
pool, or when `PGBOUNCER_MAX_DB_CONNECTIONS` plus the 83 direct connections
exceed `max_connections`. When the enabled pools add up to more than
`PGBOUNCER_MAX_DB_CONNECTIONS`, as the optional `haf-stats` and `haf-fyp`
profiles take them (156), it prints a note with the excess instead: queries
queue in pgbouncer only when every pool runs full at once, and to remove the
overcommit raise `PGBOUNCER_MAX_DB_CONNECTIONS` and `max_connections` together,
or lower an optional app's pool. The check reads pool sizes from `.env` only: a
`*_PGRST_DB_POOL` set in `compose.override.yml` or another compose file counts
at its default, so set pool sizes in `.env`. `.env.example` explains the
sizing. haf_base.yaml
bind-mounts the file into the datadir's `haf_postgresql_conf.d`, so existing
nodes pick it up too. `max_connections` changes only when PostgreSQL restarts:
the first `docker compose up -d` after upgrading recreates the haf container
(restarting hived) for the new mount. To use a different value, set
`max_connections` in a `haf_postgresql_conf.d` file that sorts after
`connections.conf`, such as `pgtune.conf`. If you raise pgbouncer's
`PGBOUNCER_MAX_DB_CONNECTIONS` or an app's connection counts past what that
budget allows, raise `max_connections` with them.

### PostgreSQL memory

The haf container sizes PostgreSQL's `shared_buffers` from the RAM it can use each time it starts:
50% of RAM, rounded down to whole GB and capped at 64GB, with a floor of 1GB (hosts under
2GB of RAM; the container log says when the cap or floor applied). A 64GB host gets 31GB, a
121GB host 60GB, a 128GB host 62GB, a 256GB host 64GB. "RAM" is the host's total memory, or the haf container's
cgroup memory limit if you give it a lower one. `effective_cache_size` is `shared_buffers` plus
the ZFS ARC limit of the memory plan, at most RAM: 94GB on a 121GB host with the fixed 10GB
margin for other services. That limit has to be applied on the host; see
[ZFS ARC limit](#zfs-arc-limit).

50% is the share at which the full API mix (hivemind, HAfAH, hived, hivesense, block explorer,
balance and reputation trackers) runs its working set from `shared_buffers` on a 121GB host; at
48GB a repeated pass over the same traffic read more from disk than the first.

The sizing does not shrink `shared_buffers` to fit small hosts. Below about 93GB of RAM the ARC
formula comes out under its 20GB minimum, so the shared segment, the 20GB ARC and the 24GB of
kernel, dirty-page and other-services reserves add up to more than RAM: by 15GB on a 64GB host (33GB
segment). What is given up is the safety margin and dirty-page headroom, not memory PostgreSQL
or the ARC already hold. On such a host, set `POSTGRESQL_SHARED_BUFFERS_GB` lower if the stack
runs short of memory. Neither budget counts hived's `shared_memory.bin` either: when it lives on
a tmpfs or ramdisk (see [Shared Memory on Ramdisk](#shared-memory-on-ramdisk) and `HAF_SHM_DIRECTORY`), its size
comes out of RAM on top of `shared_buffers` and the ARC, so lower
`POSTGRESQL_SHARED_BUFFERS_GB` or the ARC limit by that much.

`haf/entrypoint.sh`, the haf service's entrypoint, writes both values to
`haf_postgresql_conf.d/zz-memory.conf` and then runs the HAF image's own entrypoint. It rewrites
the file at every start, so existing datadirs pick the sizing up at the next
`docker compose up -d` after updating the checkout, which recreates the haf container. The file
sorts after `pgtune.conf`, `zfs.conf` and `custom_postgres.conf`, so it replaces the
`shared_buffers = 16GB` / `effective_cache_size = 48GB` that older `pgtune.conf` copies still
carry; `pgtune.conf` no longer sets either.

To choose `shared_buffers` yourself, set `POSTGRESQL_SHARED_BUFFERS_GB` (whole GB) in `.env`; it
applies to both the haf container and `memory_plan.sh`, and `effective_cache_size` follows
it. Don't edit `zz-memory.conf`, and don't set `shared_buffers` in another
`haf_postgresql_conf.d` file: a file sorting before `zz-memory.conf` is overridden, and one
sorting after it is invisible to `memory_plan.sh`'s ARC sizing.

#### ZFS ARC limit

`shared_buffers` follows RAM by itself at every haf start; the ZFS ARC limit and the huge page
reservation do not. `memory_plan.sh` shows the host's whole memory plan and applies those two.
Every node needs this once, and again when its RAM, `POSTGRESQL_SHARED_BUFFERS_GB` or the other
services on it change:

```
sudo ./memory_plan.sh                    # show the plan; changes nothing
sudo ./memory_plan.sh --apply --persist  # apply the ARC limit and huge pages now and at every boot
```

```
zfs_arc_max = RAM - (shared_buffers + 5% shared segment overhead + 2GB kernel + 12GB dirty pages + other services)
```

with a minimum of 20GB. Each line of the plan names its source: RAM, `shared_buffers` and its
shared segment (the haf container's formula, or `POSTGRESQL_SHARED_BUFFERS_GB`), the other
services, the kernel and dirty-page reserves, the ARC limit, the huge pages and
`effective_cache_size`, followed by the limits in force now (runtime and in `/etc/modprobe.d`)
and the check the haf container makes against the plan.

"Other services" is everything on the host but PostgreSQL's shared segment and the ARC itself:
every container, the haf project's own included (hived, PostgreSQL's backends, the apps, the
proxies, all marked `*`), and the processes outside containers. The script samples each cgroup's
`memory.current` minus its page cache and shared memory (`file` in `memory.stat`, so ARC-backed
file pages and an unreserved shared segment are not counted twice) once a second for 10 seconds
(`--sample-seconds`), takes each one's peak, prints them per container, and plans with the total
+25%, at least 4GB. On hbt5 (125GB RAM, 62GB of buffers in a 66GB segment), 8GB of other services
leave a 35GB ARC. A tmpfs or ramdisk `shared_memory.bin` is shared memory as well and is not
counted: lower the limit by its size. Without a cgroup v2 hierarchy (or inside a container) the
script cannot measure and plans with a fixed 10GB margin.

Two `.env` settings override the plan, and it says when one is in effect:
`HAF_OTHER_SERVICES_GB` replaces the measurement (it is used as is, without headroom), and
`ZFS_ARC_MAX_GB` sets the ARC limit outright. The haf container reads both too.

`--apply` sets `zfs_arc_max` (the ARC shrinks to it gradually) and runs `reserve_huge_pages.sh`
(see [Huge pages for PostgreSQL](#huge-pages-for-postgresql)); while haf runs, a reservation that
would change is left alone with a note on how to apply it, and `--arc-only` skips the huge pages
altogether. Without `--persist` both last until reboot, and the script warns when the boot-time
limit is larger. `--persist` makes them the boot-time values: it replaces the value of each
`zfs_arc_max` in an `options zfs` line of `/etc/modprobe.d/*.conf`, printing the old one and
keeping the line's other options, or writes `/etc/modprobe.d/haf-zfs-arc-max.conf` when no file
sets it. When the initramfs loads the zfs module (it carries its own copy of `/etc/modprobe.d`),
the script also runs `update-initramfs -u`.

A `zfs_arc_max` in `/etc/modprobe.d` that differs from the plan is taken as set by hand: `--apply`
keeps it, and the runtime limit, and says so. `--force` replaces both with the plan; setting
`ZFS_ARC_MAX_GB` makes a value the plan, so the hand-set 42GB on a host is kept, and no longer
warned about, with `ZFS_ARC_MAX_GB=42`.

At every start, the haf container compares the runtime limit
(`/sys/module/zfs/parameters/zfs_arc_max`) with the plan's and logs a warning, without failing
the start, when it is larger:

```
WARNING: ZFS ARC limit 83GB (zfs_arc_max = 89120571392) + PostgreSQL's 63GB shared segment (shared_buffers 60GB) + 18GB kernel, dirty-page and other-services reserves = 164GB, more than the 121GB of RAM; the limit for this shared_buffers is 40GB (zfs_arc_max = 42949672960). To see the host's plan, run on the host in the haf_api_node directory: sudo ./memory_plan.sh; to apply it now and at every boot: sudo ./memory_plan.sh --apply --persist; to keep a limit set by hand, set ZFS_ARC_MAX_GB in .env
```

The container cannot measure the host's other services, so it plans with `ZFS_ARC_MAX_GB` or
`HAF_OTHER_SERVICES_GB` when set. Otherwise its `effective_cache_size` uses the fixed 10GB margin,
and its check the 4GB minimum for other services: it warns only about a limit larger than any
measured plan allows (40GB on a 121GB host), never about one `memory_plan.sh` applied. It cannot see the host's
`/etc/modprobe.d` either, so it checks only the limit in force now; `memory_plan.sh` checks the
boot-time one. `zfs_arc_max = 0` means ZFS's own default, not "unlimited is fine": all of RAM but
1GB (OpenZFS 2.3 and later) or half of it (earlier), which both checks count as such. Where the
formula's 20GB minimum applies (below about 93GB of RAM), a 20GB limit passes the check although
it does not fit, as described above.

#### Huge pages for PostgreSQL

PostgreSQL runs with `huge_pages = try`: it maps its shared memory (`shared_buffers` plus lock
tables, buffer descriptors and `wal_buffers`, 50433MB for 48GB of buffers) on 2 MB huge pages when
the host has reserved enough of them, and on 4 KB pages otherwise. Hosts reserve none by default.
With 4 KB pages, random access to tens of GB of buffers spends much of its time on TLB misses;
moving hived's state to 2 MB pages made its replay 18% faster. `reserve_huge_pages.sh` reserves
them:

```
docker compose stop haf
sudo ./reserve_huge_pages.sh --persist   # --dry-run shows the count first
docker compose start haf
```

`sudo ./memory_plan.sh --apply --persist` runs it too. It sets `vm.nr_hugepages` to the shared
segment `memory_plan.sh` already leaves out of the ZFS ARC: `shared_buffers` + 5%, rounded up to whole GB (63GB = 32256 pages on a 121GB host). Reserved
huge pages are taken out of general RAM until released, and only PostgreSQL uses them; because
they are that same segment, the ARC limit counts them once. PostgreSQL uses huge pages only when
its whole segment fits, so the reservation keeps a margin over what it needs (26112 against the
25217 a 48GB PostgreSQL reported).

Stop haf first: while its PostgreSQL holds its shared memory in 4 KB pages, the reservation would
need that memory a second time, and the script refuses when the kernel does not report enough
available memory. Huge pages also need unfragmented memory, which a host that has run for a while
with ZFS seldom has; the script undoes a partial reservation and says so. `--persist` writes
`/etc/sysctl.d/60-haf-huge-pages.conf`, so the reservation is also made at boot, before memory
fragments; without it the reservation lasts until reboot. Rerun the script when RAM or
`POSTGRESQL_SHARED_BUFFERS_GB` changes. `sudo ./reserve_huge_pages.sh --release` gives the pages
back (PostgreSQL falls back to 4 KB pages at its next start).

The haf container needs nothing extra to use them: PostgreSQL maps them anonymously, which needs
no hugetlbfs mount or memlock limit, and Docker leaves the hugetlb cgroup limit unlimited. Once
PostgreSQL accepts connections, the haf container's log reports whether it took effect:

```
huge_pages_status = on: PostgreSQL's shared memory needs 25217 huge pages of 2048kB; the host has HugePages_Total 26112, ...
```

followed by a warning when PostgreSQL fell back to 4 KB pages while huge pages are reserved (they
sit unused), or when the reservation is smaller than what PostgreSQL needed. `SHOW
huge_pages_status;` in psql and `HugePages_Total` / `HugePages_Rsvd` in `/proc/meminfo` show the
same.

## Networking: IPv6 and the p2p port

By default, the stack runs hived dual-stack and exposes its p2p port:

- hived binds its p2p and web endpoints to `[::]`, accepting both IPv6 and IPv4
  (with images whose entrypoint predates dual-stack defaults, the binding stays
  `0.0.0.0`).
- the p2p port (2001) is published on the host on both address families, because
  accepting inbound peer connections improves the health of the p2p network.

Both behaviors can be overridden with a line or two in your `.env` file:

```bash
# run hived IPv4-only:
P2P_ENDPOINT="0.0.0.0:2001"

# expose the p2p port somewhere else (or effectively unexpose it):
P2P_PORT_MAPPING="12001:2001"           # alternate host port
P2P_PORT_MAPPING="127.0.0.1:2001:2001"  # host loopback only, i.e. unexposed
P2P_PORT_MAPPING="0.0.0.0:2001:2001"    # host IPv4 only
```

Notes on docker and IPv6: the `haf-network` compose network has `enable_ipv6`
set, which is safe even on hosts without IPv6 connectivity (containers just get
non-routable local addresses; the only hard requirement is that the kernel was
not booted with `ipv6.disable=1`). Docker Engine 27 or newer installs the IPv6
NAT and port-publishing rules automatically; on older engines, add
`{ "ip6tables": true }` to `/etc/docker/daemon.json` (plus `"experimental": true`
before engine 23) — without it, inbound IPv6 connections are handled by the
userland proxy, which hides the peers' real addresses from hived.

When verifying IPv6 reachability of the p2p port, test from a *different*
machine: connecting from the host to its own published port over IPv6 (and
especially via `::1`) takes a hairpin path that does not behave like a real
inbound connection. Also note that host firewall layers that insert themselves
ahead of docker's FORWARD rules (Tailscale's `ts-forward`, ufw, firewalld
custom zones) can silently drop forwarded IPv6 traffic even when docker's own
rules are correct.

## Observing node startup

After you start your HAF instance, hived will need some time to catch up to the head block
of the Hive blockchain (typically a few minutes or less if you started from a snapshot,
otherwise it will take many hours or even days depending on your hardware). You can monitor
this process using: `docker compose logs -f haf`

If syncing or replaying for the first time, HAF will delay creating indexes on its tables until the blockchain data has mostly been added to the database. This means there will be a noticeable delay near the end of the catchup period while these indexes get created. Even on a fast machine this post-sync/replay process currently takes over 2 hours to create the indexes, and another two hours to cluster the account_operations table, so be patient. Do not interrupt the process or your database will be left in an invalid state and might require another full replay.

If you enabled the "admin" profile, you can use pghero's "Live Queries" view to monitor this process (e.g https://your_server/admin/pghero/live_queries). If not, you can still observe the cpu and disk io usage by postgresql during this process if you run a tool like htop.

## After startup: Monitoring services and troubleshooting failures on your API node

Haproxy can be used to monitor the state of the various services on your HAF server:
`https://your_server_name/admin/haproxy/`

If you see a service is down, you can use an appropriate `docker compose log` command to
diagnose the issue. When diagnosing issues, keep in mind that several services depend on other services
(for example, all haf apps depend on the hived service) so start by checking the health of the lowest level
services.

You can diagnose API performance problems using pgAdmin and PgHero. pgAdmin is best for diagnosing severe problems (e.g. locked tables, etc) whereas PgHero is typically best for profiling to determine what queries are loading down your server and can potentially be optimized.

https://your_server_name/admin/

## Creating a ZFS snapshot to backup your node

Creating snapshots is fast and easy:

```bash
docker compose down  #shut down haf
./snapshot_zfs_datasets.sh 20231023T1831Z-haf-only # where 20231023T1831Z-haf-only is an example snapshot name
docker compose up -d
```

Note: snapshot_zfs_datasets.sh unmounts the HAF datasets, takes a snapshot, and remounts them. Since it unmounts the datasets, the script will fail if you have anything accessing the datasets. In particular, be sure you don't have any terminals open with a current working directory set to those datasets. In theory, the script shouldn't have to unmount the datasets before taking the snapshot, but we have occassionally encountered issues where the snapshots didn't get all needed data.

To copy a node's data to another host, see [Moving a node's datasets to another host](#moving-a-nodes-datasets-to-another-host).

## Moving a node's datasets to another host

Use this to replace a node's data with another node's copy (e.g. a freshly replayed or upgraded node
becoming a public API node), or to seed a new node from an existing one.  Don't improvise it with
`docker stop`, `zfs snapshot -r` and `zfs send -R`:

- a snapshot taken without `snapshot_zfs_datasets.sh` can carry a `shared_memory.bin` older than the
  RocksDB comment store, and hived then refuses to start (`Inconsistency in last irreversible block`);
- `zfs send -R` fails when `blockchain` is a clone of a dataset outside the tree (which
  `clone_zfs_datasets.sh` leaves behind);
- a hand-rolled `nc -l` accepts one connection, so a probe or an early sender breaks the transfer;
- the target's profiles may bind-mount directories the source never had (e.g. `hivesense/llama-cpu`),
  and `docker compose up` then fails halfway.

Two scripts cover the procedure.  `transfer_zfs_datasets.sh` sends one compressed stream per dataset,
parents first, so clones need no origin on the target (`zfs send -R` refuses such a tree:
"local origin for clone ... does not exist"); datasets are received unmounted and resumable,
re-running it skips datasets that already arrived and resumes an interrupted one, and an
incremental mode refreshes a long first copy in minutes.
`switch_zfs_datasets.sh` checks, prepares and boot-tests the copy on the target while the target's
live stack keeps serving, then swaps to it, with a one-command rollback.  The live stack is only
stopped in step 7.

Below, the source is `haf-pool/haf-datadir` on `src-host` and the target receives it as
`haf-pool/haf-datadir-20261030` on `dst-host`.  Run everything from the haf_api_node directory.

1. **Snapshot the source.**  The source stack must be stopped for the snapshot, and only for it;
   `transfer_zfs_datasets.sh` refuses snapshots that `snapshot_zfs_datasets.sh` did not take (it tags them):
   ```bash
   docker compose down
   sudo ./snapshot_zfs_datasets.sh 20261030-move
   docker compose up -d        # the transfer reads from the snapshot
   ```
2. **Plan, without sending anything** (streams, sizes, mount state, what the target already has, and a
   space verdict):
   ```bash
   sudo ./transfer_zfs_datasets.sh send --check 20261030-move dst-host:haf-pool/haf-datadir-20261030
   ```
   `SPACE: OK` means the copy fits alongside the target's live data.  `WARNING` means it fits but leaves
   the pool fuller than `--max-capacity` (default 80%; ZFS slows down past 80-90%), so `send` needs
   `--force`.  `FAIL` means it does not fit: free space first.  Destroying the target's old dataset makes
   room but removes the rollback path, so prefer another pool.
3. **Transfer.**  Over ssh (key-based; remote `zfs` runs through `sudo -n` unless you log in as root;
   under `sudo` the script uses `$SUDO_USER`'s keys):
   ```bash
   sudo ./transfer_zfs_datasets.sh send 20261030-move dst-host:haf-pool/haf-datadir-20261030
   ```
   Without ssh keys between the hosts, start a listener on the target and point the sender at it:
   ```bash
   dst-host$ sudo ./transfer_zfs_datasets.sh receive --port=7700 haf-pool/haf-datadir-20261030   # prints a token
   src-host$ sudo ./transfer_zfs_datasets.sh send --token=<token> 20261030-move tcp://dst-host:7700
   ```
   Each connection starts with a header line carrying the token.  A state request is answered with
   the target's datasets, partial receives and the outcome of the last stream; a stream connection
   carries only the `zfs send` stream, piped into `zfs recv -s` with no reply.  A connection that
   closes without a header is dropped, and one with the wrong token is refused (`ERR wrong token`,
   the sender stops), both before `zfs recv` runs.  After each stream the sender asks for the
   target's state, repeating that read-only request until it gets a whole answer, within
   `--connect-timeout` (default an hour), as it does for a refused connection; probes, start-up order
   and the listener re-arming between datasets therefore don't matter.  A stream the receiver never
   started (its connection closed first) is sent again.  A dataset that does not arrive stops the
   sender with an error naming it and the target's `zfs recv` error, e.g.
   `ERROR: receiving blockchain failed on the target: ... space quota exceeded`.  After the last
   stream the sender checks that every dataset is on the target with the snapshot, and otherwise
   exits non-zero listing each missing one (`MISSING on the target: ...`).  This transport is not
   encrypted; use it on trusted networks only.
   Streams are buffered with `mbuffer` (or `pv`) when installed (`--buffer=`).  If the transfer
   breaks, run the same command again: datasets that already hold the snapshot are skipped, and a
   dataset whose stream was cut resumes from the target's `receive_resume_token` (`zfs send -t`;
   `--check` shows it as `resume`) instead of starting over.
   The receiver logs a stream that ends before its dataset is complete and waits for the sender to
   resume.  Once a stream has arrived, it gives up with an error when no request comes for
   `--idle-timeout` (default an hour; `0` waits forever), and it cuts a stream that delivers nothing
   for that long (a sender host that vanished).  What arrived stays on the target: restart the
   receiver with the same `--token` and re-run the send.  Both hosts must run the same version of
   the script: the receiver refuses a sender of the earlier request/reply protocol.
4. **Catch up just before the swap.**  Repeat step 1 with a new name, then send only the changes;
   the target rolls each dataset back to `@20261030-move` (`zfs recv -F`) before applying them:
   ```bash
   sudo ./transfer_zfs_datasets.sh send --incremental-from=20261030-move 20261031-move dst-host:haf-pool/haf-datadir-20261030
   ```
   The receiving side refuses to roll back a dataset that has open files, so the live node is safe
   from a mistyped destination.  The rollback also removes what `prepare` (step 5) added to the copy,
   so if you catch up after it, run `prepare` again; `swap` refuses a copy that lacks a bind-mounted
   directory.  Don't catch up while the boot check runs.
5. **Write the new configuration** on the target: copy the target's `.env` to e.g. `.env.new` and
   change only
   - `TOP_LEVEL_DATASET` (and `TOP_LEVEL_DATASET_MOUNTPOINT`, if it is set explicitly) to the copy;
   - the image pins of HAF and of every app that installs into the database (`HIVE_API_NODE_VERSION`,
     `HAF_VERSION`, `HIVEMIND_VERSION`, ...) to the source's values: the database was built by those
     versions.  If the source runs apps through compose additions of its own, bring those over too
     (including their `pg_hba` rows in `PG_ACCESS`).  Image pins that the source keeps in compose files
     (e.g. a pins file in its `COMPOSE_FILE`) belong in a compose file here, added to `COMPOSE_FILE`.
     Transcribe pins only for services this host's `COMPOSE_FILE` defines.  Docker Compose does not
     reject a pin for any other service: it *creates* that service from the image alone (no profiles,
     no volumes, the image's default entrypoint), and `up` starts it.  A `haf-db-ready` pin copied from
     a source that runs `early-app-start/compose.early-app-start.yml`, on a host that does not, starts
     a second HAF that syncs from genesis into its container layer until `/` is full.  Compare
     `docker compose config --services` with and without the pins file, and read `check`'s
     "services added by the new configuration" line.

   Hostnames, TLS/proxy settings, `COMPOSE_PROFILES` and other site settings stay the target's own.
   Then check it (copy the source's env file over as e.g. `source.env` so the image check can run):
   ```bash
   sudo ./switch_zfs_datasets.sh --new-env=.env.new --source-env=source.env check
   sudo ./switch_zfs_datasets.sh --new-env=.env.new --source-env=source.env prepare
   ```
   `check` shows the copy's datasets and whether they are mounted, every directory the new
   configuration bind-mounts that the copy lacks (target-only directories), image mismatches, and the
   names of the settings that differ from the live `.env`.  Every step renders the stack the way
   `docker compose` does here with that env file, `COMPOSE_FILE` included (`check` lists the files);
   a file the live or new configuration names that does not exist is an error.  So is a file the
   source's `COMPOSE_FILE` names that this host lacks (such as its pins file): copy it from the source
   next to this checkout under the name the source's `COMPOSE_FILE` uses, or save the source's images
   instead (`docker compose config --images > source.images` on the source) and pass
   `--source-images=source.images`.  A source image without a digest matches a target image with the
   same tag and any digest (`check` says the digest was not compared); a different tag is a mismatch.  `prepare` mounts the copy, copies the
   target-only directories from the live datadir (creating them empty when the live datadir lacks them
   too) and checks again.  The transfer sends dataset properties as the source has them, so a source
   whose `haf_db_store` drifted to `canmount=on` passes that on.  Before mounting, `prepare` sets
   `canmount=off` on every dataset that `zfs_dataset_layout.sh` keeps unmounted.  If such a dataset is
   mounted, `prepare` first unmounts it so that its children stay visible: when it was mounted over
   its children, it is unmounted alone; otherwise its children are unmounted leaf-first, then
   remounted.  `check` does not count such a dataset as unmounted, and warns when it is mounted.  Both fail if any service of the new configuration would still mount the
   live datadir, or if `haf` would mount anything outside the copy other than read-only files of
   this repository (such as `connections.conf`), which `check` lists as `ok`.  `check` lists the
   services the new configuration starts that the live one does not (and those it drops), and fails
   on any service other than `haf` that runs the HAF image repository with its default entrypoint and
   no bind mount (a `command` alone still runs that entrypoint; under `--force` this is a warning).
   `prepare`, `boot-check` and `swap` run the check first and refuse on any failure before they
   mount, boot or stop anything.
6. **Boot the copy before any downtime:**
   ```bash
   sudo ./switch_zfs_datasets.sh --new-env=.env.new --source-env=source.env boot-check
   ```
   This snapshots the copy recursively as `@switch-boot-check`, starts HAF alone on it as a separate
   compose project (`<PROJECT_NAME>-boot-check`, with its own network and the p2p port published on
   127.0.0.1 only, whatever other ports the configuration's compose files give HAF), waits up to
   `--boot-timeout` (default 1 hour) for it to become healthy, failing at once on hived's
   shared-memory/RocksDB inconsistency error, then stops it cleanly and removes the project.
   HAF syncs while it runs, and the state hived reopens with can then lag the HAF database ("HAF
   database irreversible top block ... is above hived head block"), so the boot check finally rolls
   the copy back to `@switch-boot-check` with `rollback_zfs_datasets.sh` (which syncs and drops caches
   first) and destroys that snapshot.  The copy is left as received plus what `prepare` added; it
   does this after a failed boot check too.  A passed boot check then runs the check `swap` runs.  If the rollback cannot run (e.g. a container still holds
   the copy), the boot check prints the two commands that finish it, and refuses to run again while
   `@switch-boot-check` exists.  A copy that was started any other way must likewise be rolled back
   to its received snapshot (and `prepare` re-run) before `swap` starts it for real.
7. **Swap:**
   ```bash
   sudo ./switch_zfs_datasets.sh --new-env=.env.new --source-env=source.env swap
   ```
   It re-runs the check, stops the live stack, saves `.env` as `.env.before-switch.<time>`, installs
   `.env.new` as `.env` and starts the stack on the copy.  The old datasets are left untouched.
   `swap` and `rollback` ask for confirmation; without a terminal (e.g. `ssh host sudo ...`) they
   exit non-zero before stopping anything ("refusing: no terminal to confirm; pass --force") unless
   given `--force`.
   If `docker compose down` removes every container but fails to remove a network ("has active
   endpoints": the daemon kept a stale endpoint), the switch warns and goes on, since `up` reuses or
   recreates the network.  Any failure once the stack is stopped prints which configuration `.env`
   holds and the command that starts the node on it.  If `up` itself fails on the stale network and
   `docker ps` lists no containers, restart the Docker daemon (`systemctl restart docker`) and run
   that command, or `rollback`.
8. **Roll back if needed:**
   ```bash
   sudo ./switch_zfs_datasets.sh rollback     # or --restore-from=.env.before-switch.<time>
   ```
   stops the stack, restores the newest `.env.before-switch.*` and starts the stack on the old datasets.
9. **Delete the old datasets** only once the node runs well on the copy, as a separate, explicit step;
   nothing above deletes them, and afterwards there is nothing to roll back to:
   ```bash
   zfs list -r -t all haf-pool/haf-datadir     # review what will be deleted
   sudo zfs destroy -r haf-pool/haf-datadir
   ```
   If a dataset elsewhere is a clone of one of these snapshots, `zfs destroy` refuses; `zfs promote`
   that clone first.

`ci/scripts/test-zfs-transfer.sh` exercises the transfer end to end on two throwaway file-backed
pools: datasets of a few KiB, a clone of an out-of-tree origin, a stream cut partway and resumed, a
target out of space, and an incremental catch-up (run it as root on a host with ZFS; it skips,
naming the reason, elsewhere).  CI does not run
it: its runners have no ZFS.  `ci/scripts/test-switch-compose-files.sh` checks that every step of
`switch_zfs_datasets.sh` uses the compose files each env file's `COMPOSE_FILE` selects; it needs only
`docker compose` (no daemon, no ZFS, no root).

## Deleting Hivemind data from your database (or a similar app's data)

You may want to remove the Hivemind app's data from your database -- either because you no longer
need it and want to free the space, or because you want want to replay your Hivemind app from
scratch, which is required for some upgrades.

To delete the data:

- stop Hivemind, but leave the rest of the stack running: `docker compose down hivemind-install hivemind-block-processing hivemind-server`
- run the uninstall script: `docker compose --profile core --profile hivemind-uninstall up hivemind-uninstall`
- you'll see the results of a few sql statements scroll by, and it should exit after a few seconds

The Hivemind data is now gone.

### Run install and uninstall services with `up`, not `run`

Start an install or uninstall service with `docker compose up <service>`, never with
`docker compose run`. HAF's PostgreSQL trusts each install/uninstall role only from that
service's own container, matched by its DNS name `<project>-<service>-1.<network>` (the
`PG_ACCESS` rules in `haf_base.yaml`). A `compose run` container is named
`<project>-<service>-run-<id>` instead, matches no rule, and fails with
`fe_sendauth: no password supplied`. `--no-deps` works with `up` just as with `run`.

`--profile core` is needed because each uninstall service depends on `haf`. Stop the app's
block-processing and API services first, as shown above for Hivemind. The uninstall
command for each app:

| App | Command |
|---|---|
| Hivemind | `docker compose --profile core --profile hivemind-uninstall up hivemind-uninstall` |
| HAfAH | `docker compose --profile core --profile hafah-uninstall up hafah-uninstall` |
| Balance Tracker (standalone) | `docker compose --profile core --profile balance-tracker-standalone-uninstall up balance-tracker-uninstall` |
| Reputation Tracker | `docker compose --profile core --profile reputation-tracker-uninstall up reputation-tracker-uninstall` |
| NFT Tracker | `docker compose --profile core --profile nft-tracker-uninstall up nft-tracker-uninstall` |
| HAF Block Explorer (and its balance tracker schema) | `docker compose --profile core --profile block-explorer-uninstall up block-explorer-uninstall-balance-tracker` |
| HAF Stats | `docker compose --profile core --profile haf-stats-uninstall up haf-stats-uninstall` |
| HAF FYP | `docker compose --profile core --profile haf-fyp-uninstall up haf-fyp-uninstall` |
| Hivesense | `docker compose --profile core --profile hivesense-uninstall up hivesense-uninstall` |
| HafSQL | `docker compose --profile core --profile hafsql-uninstall up hafsql-uninstall` |

The HAF Block Explorer command runs `block-explorer-uninstall` first, as a dependency.
HAF Stats and HAF FYP refuse to uninstall while pgbouncer still holds connections for their
roles; the comments above their uninstall services in `haf_stats.yaml` and `haf_fyp.yaml`
list the services to stop first.

Install services run on their own when you `docker compose up -d` with the app's profile.
To rerun one by hand, likewise use `up`, e.g.
`docker compose --profile core --profile hivemind up hivemind-install`.  While the app's API is
up, its PostgREST holds the app's lock: an install run this way skips if its version is already
installed, and fails if it would upgrade the app; stop the PostgREST first (see
[PostgREST servers hold their app's lock](#postgrest-servers-hold-their-apps-lock)).

If you're uninstalling Hivemind permanently, then remember to remove the `hivemind` profile from your `.env` file's `COMPOSE_PROFILES` line so it doesn't start automatically next time you do a `docker compose up -d`.

If you're upgrading to a new version of hivemind:
- if you're upgrading to a pre-release version, you'll need to set `HIVEMIND_VERSION` in your `.env` file to the correct tag for the version you want to run.  If you're just upgrading to a new release version (the ones tagged `haf_api_node`), you can leave this alone.
- run `docker compose pull` to grab the new version
- stop the block processing of the apps that depend on hivemind, if you run them: `docker compose stop haf-fyp-block-processing hivesense-sync` (see below for why)
- run `docker compose up -d` to bring up all services.  This should run hivemind's install, then launch the block processing container.
- you can monitor Hivemind's sync process by watching the logs from `docker compose logs -f hivemind-block-processing`.  In a few short days, your Hivemind app should be fully synced and ready to handle API requests.

What hivemind's install step does on an upgrade:

- `hivemind-install` runs `setup --upgrade-schema` (`hive upgrade_schema`).  On an existing
  database this applies the new version's table changes (new tables, altered columns) as well
  as reloading its functions and views; on a fresh database it creates the schema, exactly as a
  plain install does.  Without the table upgrade, a new version whose code expects a new table
  crash-loops in `hivemind-block-processing` (e.g. `UndefinedTable` from `app_restore_indexes`).
- The install needs the exclusive `hivemind` lock (see
  [Advisory-lock coordination](#advisory-lock-coordination-between-installers-and-block-processors)).
  While anything else holds the shared lock on `hivemind` -- `hivemind-postgrest-server` while
  it serves (`postgrest_app_lock_hivemind`; a full `docker compose up -d` stops it before a
  changed install, `up -d <service>` does not), `haf-fyp-block-processing` and `hivesense-sync`
  -- the install does not run.  Its log says
  `Skipping install: lock on hivemind held by <holders>`.
- Locked out with nothing to install (a rerun at the installed version), the install exits 0.
  Locked out of an **upgrade**, it fails, so `hivemind-block-processing`, `hivemind-server` and
  the other services waiting for `service_completed_successfully` do not start the new code on
  the old schema (which crash-loops `hivemind-block-processing`, dropping and restoring its
  foreign keys on each start).  Images with hivemind#456 (built from hivemind's develop after
  it, e.g. `92f25270`) fail it themselves; images without it, the `1.28.8` release included,
  exit 0, and `hivemind-install`'s entrypoint
  ([`install_lock/hivemind_install.sh`](install_lock/README.md#hivemind)) fails it instead: it
  compares the image's revision with the one the database records
  (`hivemind_app.hive_state.hivemind_git_rev`), and exits 1 when they differ:

  ```
  Cannot install hivemind revision <new>: the install exited 0, but the database is at revision <old>. NOTICE:  Skipping install: lock on hivemind held by postgrest_app_lock_hivemind (pid=...) To upgrade: ...
  ```

  `docker compose up -d` then exits non-zero (`service "hivemind-install" didn't complete
  successfully: exit 1`).  To upgrade, stop the holders the message names, then bring the stack
  up again; the install runs, then the stopped services start on the new schema:

  ```
  docker compose stop hivemind-postgrest-server hivemind-postgrest-rewriter haf-fyp-block-processing hivesense-sync
  docker compose up -d
  ```

  Run on its own, without this entrypoint, the minimum image for a safe upgrade under the lock
  is one with hivemind#456; with it, any hivemind image fails visibly.  A run that replaces the
  entrypoint (`docker compose run --entrypoint ...`) is not checked.
- If one of the version's migrations requested it, the upgrade ends with a `VACUUM FULL` of the
  database (log line `Attempting to run VACUUM FULL on upgraded database`; otherwise
  `Skipping VACUUM FULL on upgraded database (no vacuum request)`).  That can take a long time on
  a mainnet database, and every service that waits for `hivemind-install` to complete waits for
  it too.

## HafSQL

HafSQL (the `hafsql` profile, `hafsql.yaml`) reads tables that other apps in this stack own:
`hafbe_bal.*` and `hafbe_app.*` from the HAF Block Explorer, `reptracker_app.*` from the
Reputation Tracker and `hivemind_app.*` from Hivemind.  Enable it together with the `apps`
profile (or `hafbe`, `hivemind` and `reputation-tracker`); with the block explorer missing,
`docker compose up` refuses to start it with a dependency error.  It no longer has per-module
switches: since 2.7.0 it always syncs everything.

Upgrading a database last run by HafSQL 2.6.1 or older to 2.7.x is not instant.  On first
start, 2.7.x drops `hafsql.comments_table` and resyncs comments, deleted comments and
paid/pending rewards from block 0, which takes more than a day on mainnet; HafSQL's comment
data is incomplete until it catches up.  It also repairs account metadata and comment titles
in place.  Operations, accounts and indexes are kept, so this is far shorter than a fresh
install.

## Advisory-lock coordination between installers and block-processors

When you bring the stack up in pieces — `docker compose up` for one profile, then later for another — Docker Compose will re-run install services that are transitive dependencies of the newly-added profile's services. Some installers (notably hivemind's) perform destructive schema operations (e.g. `DROP TYPE`/`CREATE TYPE`) that would race destructively with an actively-running block-processor against the same schema.

To prevent this, every patched block-processor takes a Postgres **shared** advisory lock on each app it depends on at startup; every patched installer tries an **exclusive** lock on its own app and exits cleanly (no schema changes) if any block-processor is holding the corresponding shared lock.

### How it works

Three helper functions live in the `hive_fork_manager` extension and are available to all apps:

- `hive.acquire_app_block_processor_locks(text[])` — used by BPs. Takes a shared lock on each listed app. Polls every 1s and `RAISE NOTICE`s on first miss and every minute after; silent when acquired immediately.
- `hive.try_acquire_app_install_lock(text)` — used by installers. Tries an exclusive lock once; on contention, `RAISE NOTICE`s which sessions are holding the lock and returns false. The installer should then exit 0.
- `hive._try_app_lock(text, boolean)` — internal helper.

Lock keys are computed as `(hashtext('hive_fork_manager_app_lock'), hashtext(app_name))` using Postgres's two-int advisory-lock form, which makes both values visible in `pg_locks` for diagnostics. The session's `application_name` should be set before any lock call so the "held by" output is human-readable.

To see who currently holds a lock:
```sql
SELECT l.locktype, l.granted, l.classid, l.objid, a.application_name, a.pid
FROM pg_locks l JOIN pg_stat_activity a ON a.pid = l.pid
WHERE l.locktype = 'advisory';
```

### Which services participate

| App | Block-processor takes shared on… | Installer takes exclusive on… |
|---|---|---|
| hivemind | `hivemind` (via `hive sync` / `hive build_schema`) | `hivemind` (via `hive build_schema` / `upgrade_schema`) |
| hivesense (block-processing, SQL) | `hivemind`, `hivesense` | `hivesense` (via `install_app.sh`) |
| hivesense-sync (Python) | `hivemind`, `hivesense` | (same installer as above) |
| proxy-whitelist | `hivemind`, `proxy-whitelist` | `proxy-whitelist` (via `install_app.sh`) |
| haf_fyp (block-processing, SQL) | `haf_fyp`, `hivemind` | `haf_fyp` (via `install_app.sh`) |
| haf_fyp-ranker (Python) | `haf_fyp` | (same installer as above) |
| haf_stats (block-processing; images with hive/haf_stats#157) | `haf_stats` | `haf_stats` (via `install_app.sh`) |

The installers of balance_tracker, reputation_tracker, nft_tracker and haf_block_explorer take their app's exclusive lock too (`install_app.sh` through `install_with_app_lock.py`; under the block explorer, the `hafbe_bal` install of balance_tracker takes `haf_block_explorer`). haf_stats' installer takes none, nor does hafah's in the 1.28.8 image this stack runs (HAfAH#113 adds it on HAfAH's develop).

### PostgREST servers hold their app's lock

A block-processor's lock protects the schema only while the block-processor runs, and hafah has none. So each app's PostgREST holds the same shared lock while it serves (`postgrest/entrypoint.sh`, set by `HAF_APP_LOCK` and `HAF_APP_LOCK_DB_URI` on the service): a rerun of the install under the live API — a plain `docker compose up -d`, or `up -d <service>` pulling the installers back in — skips instead of dropping the functions the API is calling. PostgREST cannot hold the lock itself, since session locks do not survive transaction-mode pgbouncer, so the entrypoint holds it on a direct connection of its own to `haf` (hence a `PG_ACCESS` row per PostgREST), with `application_name` `postgrest_app_lock_<app>`.

| PostgREST | Holds | Restarts with (`depends_on: restart: true`) |
|---|---|---|
| hivemind-postgrest-server | `hivemind` | hivemind-install |
| hivesense-postgrest | `hivesense` | hivesense-install-schema |
| proxy-whitelist-postgrest | `proxy-whitelist` | proxy-whitelist-install |
| block-explorer-postgrest | `haf_block_explorer` | block-explorer-install-schema, block-explorer-install-balance-tracker |
| balance-tracker-postgrest | `balance_tracker` (standalone; inert under the block explorer, whose PostgREST covers `hafbe_bal`) | balance-tracker-install, block-explorer-install-balance-tracker |
| reputation-tracker-postgrest | `reputation_tracker` | reputation-tracker-install |
| nft-tracker-postgrest | `nft_tracker` | nft-tracker-install |

An upgrade installs when you run a full `docker compose up -d`: a changed install is recreated, and compose stops every PostgREST that restarts with it before running it, so the lock is free; the PostgREST and its rewriter then restart on the new schema (see [Launch procedure](#launch-procedure)). That is why a PostgREST must restart with **every** install that takes its lock, and why block-explorer-postgrest restarts with the `hafbe_bal` install too. A plain `docker compose up -d` that reruns an install already at its version skips it with exit 0 and restarts neither the PostgREST nor its rewriter.

An install that finds the lock held and would **upgrade** the app fails instead of skipping, so the old schema does not go on serving under the new image unnoticed. That happens with `up -d <install>` or `up -d <block-processing>` after a version bump: the PostgREST is outside what compose manages in that run, so it is not stopped. The install exits 1, and its log names both versions, the holder and the recovery:

```
Cannot install nft_tracker version <new>: the installed version is <old>, and the install lock is held by NOTICE:  Skipping install: lock on nft_tracker held by postgrest_app_lock_nft_tracker (pid=...). ... To upgrade: stop nft_tracker-postgrest and any other holder of the lock, rerun the install, then start them again.
```

`up -d <block-processing>`, `up -d --wait <install>` and the next full `up -d` exit non-zero (`service "<install>" didn't complete successfully: exit 1`); a plain `up -d <install>` returns before the install ends, so check `docker compose ps -a <install>` or its log. The PostgREST keeps serving the old version meanwhile. A later full `up -d` does not repair it: the install is then up to date, so compose reruns it without stopping the PostgREST, and it fails again. To upgrade, stop the PostgREST that holds the lock (the table above; the message names it by lock, e.g. `haf_block_explorer-postgrest` is `block-explorer-postgrest`) and its rewriter, and any block-processor it names, then run `docker compose up -d`:

```
docker compose stop nft-tracker-postgrest nft-tracker-postgrest-rewriter
docker compose up -d
```

The install runs, then the PostgREST and its rewriter start on the new schema. Running an install by hand while its API is up (`docker compose run`, `compose restart <install>`) behaves the same way: it skips the installed version and fails an upgrade; stop the PostgREST first.

The app images carry an older `install_with_app_lock.py`, which skips an upgrade as it skips a rerun, and their installers pass it no version. So the installs of balance_tracker (both schemas), reputation_tracker, nft_tracker, haf_block_explorer and hivesense mount [`install_lock/`](install_lock/README.md) over it: common-ci-configuration's wrapper from #85, pinned by commit, run with the version the image installs and a query of the version installed (`HAF_APP_INSTALLED_VERSION_QUERY` on the service). Not covered: proxy-whitelist records no version, so its install still skips an upgrade (with a warning that upgrade detection is off); hivemind's installer is its own, and `hivemind-install` runs [`install_lock/hivemind_install.sh`](install_lock/README.md#hivemind) instead, which fails an upgrade the lock skipped (see [hivemind's upgrade](#deleting-hivemind-data-from-your-database-or-a-similar-apps-data) above). If the installed version cannot be read (e.g. a permission error), the install warns and skips.

Not covered: hafah and haf_stats (their installers take no lock), and haf_fyp (its API role `haf_fyp_user` has no USAGE on schema `hive`, by design). proxy-whitelist is covered only on HAF versions whose install lock does not check the HAF app registry (1.28.x): it registers as `proxy_whitelist_app` but locks `proxy-whitelist`, and newer HAF installs an app without its lock when no app is registered under the lock's name.

The holder fails open: when it cannot take or keep the lock, the API serves anyway, the PostgREST's log says `app lock: WARNING: not holding the shared HAF lock on <app>` (at most every 5 minutes while it keeps failing), and it retries every 5 seconds, so the lock is back soon after `haf` restarts. On HAF versions with `hive._app_broken_reason`, it releases the lock of an app HAF reports broken, as block-processors do, so the install that repairs the app is not kept out; that check runs as the app's API role, so an app health function the API role cannot run counts as broken and the lock is never held. `ci/scripts/test-postgrest-app-lock.sh` tests this against a stub stack.

Block-processors connect directly to postgres (not via pgbouncer), which is what lets the simple session-lifetime model work — advisory locks are session-scoped and would be silently released by transaction-pool connection recycling.

### Operational notes

- Hivesense-sync (Python) re-acquires its locks inside `ensure_connection_alive` after any reconnect, since psycopg drops the session on idle-close.
- Shell-based installers (hivesense, proxy-whitelist, and any future apps that adopt the pattern) self-re-exec through `install_with_app_lock.py` at the top of `install_app.sh`. The wrapper opens a psycopg2 connection, takes the exclusive lock, then runs the install script as a subprocess; the lock is held continuously across every internal `psql` invocation and released when the wrapper exits (cleanly, on signal, or on crash). The wrapper lives in the `common-ci-configuration/psql` base image, which is now the common base for all HAF app installers including hivesense and proxy-whitelist.
- Hivemind's installer holds the lock continuously across its destructive Python phase via `hive upgrade_schema` (`hive build_schema` without `--upgrade-schema`), which is the only destructive step. Its preceding shell-level install (`install_app.sh`) is non-destructive (function checks, `ALTER DATABASE`, `GRANT`), so it doesn't need wrapper protection.
- The dependency list for each BP is hardcoded in its main-loop source. The starting set reflects compose `depends_on` plus known cross-app schema reads (hivesense and proxy-whitelist both query `hivemind_app.*`); expand the lists if a new race is discovered.

# Scripts in the haf_api_node Directory

## use_develop_env.py
This script updates the `.env` file in the `haf_api_node` repository with the short git hashes of other repositories in the specified directory. It scans the given directory for git repositories, retrieves their remote URLs and short git hashes, and updates the `.env` file accordingly.

Usage:
```
python3 use_develop_env.py <path_to_directory>
```

## make_ramdisk.sh
This script creates a ramdisk and mounts it to the `/mnt/haf_shared_mem` directory. It sets the size of the ramdisk to 8GB and changes the permissions to allow read/write access for all users.

Usage:
```
sudo ./make_ramdisk.sh
```

## Email Alerts

HAF API Node supports email notifications when services go down. To enable email alerts, configure the appropriate environment variables in your `.env` file. See `.env.example` for detailed configuration instructions.

## clone_zfs_datasets.sh
This script clones an existing ZFS dataset to create a new dataset. It is useful for creating backups or duplicating datasets for testing purposes. The script takes the source dataset and the target dataset as arguments and performs the cloning operation.

Usage:
```
sudo ./clone_zfs_datasets.sh <source_dataset> <target_dataset>
```
Example:
```markdown
sudo ./clone_zfs_datasets.sh haf-pool/haf-datadir haf-pool/haf-datadir-test-upgrade
```
To copy datasets to another host instead, see
[Moving a node's datasets to another host](#moving-a-nodes-datasets-to-another-host).

## snapshot_zfs_datasets.sh
This script creates a ZFS snapshot of the HAF datasets. It unmounts the datasets, takes a snapshot, and then remounts them. It also provides options for handling log files during the snapshot process.

Usage:
```
sudo ./snapshot_zfs_datasets.sh [--env-file=filename] [--public-snapshot] [--temp-dir=dir] [--swap-logs-with-dataset=dataset] snapshot-name
```
Options:
- `--env-file=filename`: Specify the environment file to use.
- `--public-snapshot`: Move log files to /tmp before taking the snapshot, then restore them afterwards.
- `--temp-dir=dir`: Use a different temp directory (use if /tmp isn't big enough).
- `--swap-logs-with-dataset=dataset`: Swap the logs dataset with an empty dataset before taking the snapshot, then swap back afterwards.

Example:
```
sudo ./snapshot_zfs_datasets.sh 20231023T1831Z-haf-only
```

After syncing, the script drops the host's page cache (`echo 3 > /proc/sys/vm/drop_caches`), as
`rollback_zfs_datasets.sh` does too. Set `HAF_SKIP_DROP_CACHES` to any non-empty value, in the
environment or in `.env`, to skip the drop: it is meant for tests on small synthetic datasets and for
operators who know they do not want the host's whole cache emptied. The `sync` still runs.

Snapshots carry the property `haf_api_node:taken_by=snapshot_zfs_datasets.sh`, which
`transfer_zfs_datasets.sh` requires before it sends one to another host.

Before unmounting, the script checks that `shared_memory.bin` is the state hived flushed at its last
clean shutdown (`shared_memory_freshness.sh`), and asks before going on (`--force` goes on) when it
is not. hived writes the file through a shared mapping, which doesn't reliably update its mtime (on
a tmpfs ramdisk it can stay hours behind), so the evidence is hived's log in `logs/hived/default`:
the last run that opened the database must have logged `Database flushed at last irreversible
block: N`, `blockchain/` must not have been written more than 5 minutes after that, and
`shared_memory.bin` must have been modified since that run opened the database. Without that log it
falls back to requiring `shared_memory.bin`'s mtime within 5 minutes of the newest write in
`blockchain/`. It prints which source it used and the times it compared.

## transfer_zfs_datasets.sh and switch_zfs_datasets.sh
Copy a node's datasets to another host and switch that host over to them.  See
[Moving a node's datasets to another host](#moving-a-nodes-datasets-to-another-host) for the
procedure, and `--help` of each script for all options.

## rollback_zfs_datasets.sh
This script rolls back ZFS datasets to a specified snapshot. It unmounts the datasets, rolls them back to the named snapshot, and then remounts them. This process will result in the loss of all data on those datasets since the snapshot.

Usage:
```
sudo ./rollback_zfs_datasets.sh [--env-file=filename] [--zpool=zpool_name] [--top-level-dataset=dataset_name] snapshot-name
```
Options:
- `--env-file=filename`: Specify the environment file to use.
- `--zpool=zpool_name`: Specify the ZFS pool name.
- `--top-level-dataset=dataset_name`: Specify the top-level dataset name.

Example:
```
sudo ./rollback_zfs_datasets.sh --env-file=.env --zpool=haf-pool --top-level-dataset=haf-datadir snapshot_name
```
# hived-only mode

Instead of running a full HAF API stack, you can configure this to run a consensus node instead of a full
HAF node.  You might want to do this to run a witness or a P2P seed node with greatly reduced system
requirements as compared to a full HAF node.

To run hived-only, specify `COMPOSE_PROFILES="hive"` in your .env file.  This option is mutually exclusive
with the HAF-related profiles like _core_, _apps_, _servers_, etc.  The stand-alone hived will use the same
directories to store its blockchain, shared memory, and log files, so it cannot be run alongside HAF in the
same directories.

Setting up a hived-only node is generally similar to a setting up a full HAF node:
 - copy `.env.example` to `.env`, set the `hive` profile, choose your data directories
 - run the `create_zfs_datasets.sh` or `create_directories` scripts to set up the directory structure.
   This will create several directories that are unused (but harmless) in a hive-only configuration
 - if you have a local copy of the blockchain, copy/clone it into the blockchain directory and set
   `ARGUMENTS="--replay-blockchain"`
 - run `sudo ./assisted_startup.sh` to run the sync or replay efficiently



