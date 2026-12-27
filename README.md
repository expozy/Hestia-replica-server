# hestia-standby — a warm standby for a HestiaCP server

Version 1.0 (2026-12-27)

`hestia-standby-en.sh` keeps a second HestiaCP server as an up-to-date copy of your live one. It runs on the **standby**, pulls from the live server over SSH on a schedule, and lets you move the traffic to the standby with one command when the live server dies.

It is not real-time replication and not a cluster. It is a scheduled copy plus a controlled takeover.

> **Status: tested in a lab, not yet on a production pair.** See "How it was tested" before you rely on it. Try it with one small account first.

## What it does on every run

For each account (all except the admin account and the ones you exclude):

- **Hestia settings** — web domains, aliases, SSL certificates, DNS zones, mail domains and mailboxes, databases and their users, cron jobs. They are applied on the standby through Hestia's own `v-rebuild-*` commands, so the standby is a normal Hestia account, not a pile of files.
- **Files** — `/home/USER` with rsync (only what changed). `conf/`, `tmp/`, `.cache/` and `web/*/logs/` are left out.
- **Mail** — the Maildir folders, with rsync.
- **MySQL/MariaDB databases** — a full dump per database, downloaded to a file, checked for completeness and only then imported. Databases that were not written to since the last run are not dumped at all.

Things it adjusts on the way:

- Site IP addresses are replaced with the standby's own address (the public one if the server is behind NAT), and the same is done inside the DNS zone records.
- Customer cron jobs are kept **suspended** on the standby, so they never run on two servers. They are switched on at takeover.
- An account suspended on the live server is suspended on the standby too.
- A web template missing on the standby is fetched from the live server.

Nothing is written on the live server. It is only read from.

## What it does not copy

- The admin account and server-wide configuration: PHP versions and extensions, `my.cnf`, firewall, Hestia settings, exim/dovecot/nginx global config.
- PostgreSQL data, and databases on a remote database host.
- Webmail data (Roundcube/SnappyMail address books and preferences).
- PHP sessions (`tmp/`).
- The `.sh` hook script of a web template. Hestia runs it as root, so the script only tells you it exists.

## Requirements

- Two servers with HestiaCP and the **same web stack** (`WEB_SYSTEM`, `WEB_BACKEND`, `PROXY_SYSTEM`). The same Hestia version is strongly recommended.
- The same PHP versions installed on both. `sync --dry-run` lists what is missing.
- Root SSH from the standby to the live server, with a key. The script creates a dedicated key.
- On the standby: bash 4.4+, `ssh`, `rsync`, `flock`, `gzip`, `sha256sum`, the MariaDB/MySQL client. `curl` and `jq` only for the Cloudflare step.
- On the live server: `rsync` and `mysqldump`/`mariadb-dump`.
- Free disk space on the standby for the data plus one compressed dump per database.

## Quick start

On the standby server, as root:

```bash
install -m 700 hestia-standby-en.sh /usr/local/sbin/hestia-standby-en.sh

hestia-standby-en.sh setup            # address of the live server, SSH key, checks
hestia-standby-en.sh sync --dry-run   # shows what would change, changes nothing
hestia-standby-en.sh sync ACCOUNT     # try one account first
hestia-standby-en.sh sync             # then all of them
hestia-standby-en.sh timer 15         # run every 15 minutes
hestia-standby-en.sh status           # last good copy per account, problems
```

`setup` shows the SSH fingerprint of the live server for you to confirm, creates the key and prints the line to add to `/root/.ssh/authorized_keys` there. It can add the line itself if root password login is allowed; the password is typed into SSH's own prompt and is not stored.

Accounts that already exist on the standby are not overwritten until you agree (`setup` asks, or `sync --adopt ACCOUNT`).

## Commands and options

| Command | What it does |
|---|---|
| *(no command)* | menu |
| `setup` | configure the live server, key and addresses |
| `sync [account...]` | one run, all accounts or only the listed ones |
| `status` | role, schedule, last run, state per account |
| `timer MIN` / `timer off` | install or remove the cron schedule (5, 10, 15, 20, 30, 60, 120 ... 1440 minutes) |
| `takeover` | this server takes over the work |
| `cf-undo` | revert the last Cloudflare change |
| `standby` | this server becomes a standby again |

Options for `sync`: `-n/--dry-run`, `--no-files`, `--no-db`, `--force`, `--allow-deletes`, `--adopt`, `-q/--quiet`.
Options for `takeover` and `cf-undo`: `--cf-token-file FILE`, `--cf-old-ip`, `--cf-new-ip`.

Exit codes of `sync`: `0` all good, `1` notes or failures, `2` the live server cannot be reached, `3` another run is in progress.

## Takeover

```bash
hestia-standby-en.sh takeover
```

1. Shows how old the copies are. If the live server still answers, it offers one last copy.
2. Asks for confirmation. Then it stops the schedule, marks this server as live and switches the customers' cron jobs on.
3. Optionally updates Cloudflare: it reads your zones with an API token and lists the records that point to the old address. **Nothing is changed until you answer yes to that list** (the default is no). `cf-undo` reverts the change.

Cloudflare details:

- Token permissions: Zone → DNS → Edit and Zone → Zone → Read. The token is typed at a hidden prompt, or comes from `CF_API_TOKEN` or `--cf-token-file`. It is never written to disk or to the log and is not accepted on the command line.
- Only records of domains hosted on this server are changed: the domain itself, its aliases, `www.`, `ftp.`, `*.`, mail names when the mail domain is here, and TXT records (SPF) that mention the old address. Other subdomains and other domains are listed as "staying".
- Only A and TXT records. AAAA records are not touched.

After takeover `sync` refuses to run on this server, so the old server cannot overwrite the new data.

If you do not use Cloudflare, skip that step and change DNS your own way.

## Coming back after an outage

The old server comes back with stale data. Do not point DNS straight back to it.

1. Put the same script on the old server and run `setup` there with the address of the server that is live now. It becomes the standby.
2. Run `sync --adopt`. Anything that exists only on the old server (for example a site created just before the outage) is listed and is **not deleted** until you run `sync --allow-deletes ACCOUNT`.
3. If you want the work back on the old server: `takeover` on it, then `standby` on the other one.

## Safeguards

- A dump is imported only after it has arrived complete. A broken or cut dump leaves the standby database untouched.
- If a site or mail folder is missing on the live server (failed disk, empty mount), the files on the standby are not touched.
- More than `MAX_OBJ_DELETE` (3) domains/databases missing at once are not deleted without `--allow-deletes`.
- At most `MAX_DELETE` (20000) files are deleted per account per run; the rest follow on later runs.
- After new settings are applied the web server config is tested. If the test fails, the previous settings are restored.
- A lock prevents overlapping runs. On scheduled runs the same problem is reported once, not every 15 minutes.
- The script refuses to run if the configured live server is this same machine, or if its SSH fingerprint has changed.

## Settings

`/etc/hestia-standby.conf` is written by `setup` and can be edited. It holds no passwords or tokens.

| Key | Default | Meaning |
|---|---|---|
| `SRC_HOST`, `SRC_PORT`, `SRC_KEY` | – / 22 / `/root/.ssh/hestia-standby_ed25519` | the live server and the key |
| `SRC_PUBLIC_IP` | – | public address of the live server (what Cloudflare points to) |
| `DST_IP` | first Hestia IP | address of this server the sites are bound to |
| `EXCLUDE_USERS`, `ONLY_USERS` | empty | accounts to skip / the only accounts to copy |
| `SYNC_MAIL` | `yes` | copy mailboxes |
| `EXTRA_EXCLUDES` | empty | more paths under `/home/USER` to skip |
| `MAX_DELETE`, `MAX_OBJ_DELETE` | 20000 / 3 | deletion limits |
| `BWLIMIT` | 0 | rsync speed limit, KB/s |
| `DB_MIN_INTERVAL` | 0 | check databases at most once in this many minutes |
| `DB_QUICK_CHECK` | `yes` | skip the dump of unchanged databases |
| `DB_FORCE_HOURS` | 24 | full dump at least this often |
| `KEEP_DUMPS` | `yes` | keep the last dump of every database on the standby |

Other files: state in `/var/lib/hestia-standby`, log in `/var/log/hestia-standby.log`, schedule in `/etc/cron.d/hestia-standby`.

## Limitations

- The standby is behind by the schedule interval. Whatever was written after the last copy is lost at takeover. Mail delivered to the old server in that window stays there.
- Databases are copied as full dumps. Large, busy databases mean load on the live server; use `DB_MIN_INTERVAL`.
- Takeover is manual by design. There is no automatic failover.
- The key gives the standby root access to the live server. Restrict it with `from="STANDBY_IP"` in `authorized_keys`; `setup` prints the exact text.
- If both servers upload nightly Hestia backups to the same remote storage, the archives will mix. Give the standby its own folder or disable its backups.
- Let's Encrypt renewals on the standby cannot succeed while DNS points elsewhere. Certificates are copied from the live server on every change instead.
- Changes made by hand on the standby are overwritten. If you edit a standby database yourself, run `sync --force`.

## How it was tested

- **Lab rig, 170 automated checks**, run against this English edition and the original edition: two server trees with real OpenSSH, rsync and two MariaDB 10.11 instances. Covered: first copy, changed/new/deleted files and mail, changed rows, tables, views and sequences, new and deleted domains and databases, broken and cut dumps, a connection dropped mid-run, rollback of bad settings, suspended accounts, IDN domains, NAT, a cron-like environment, takeover, Cloudflare change and undo, and the full cycle of failing over and coming back.
- **Hestia's own scripts** from the Hestia git repository (development branch, 1.11.0~alpha, December 2026) were executed in a sandbox with this script driving them: creating an account from copied settings (system user and password hash), nginx vhosts, PHP-FPM pools, database and database user, cron, deleting a domain, suspend and unsuspend.

Not done:

- No run on a production pair of Hestia servers, and none on a stable Hestia release (1.9.x).
- No real nginx, PHP-FPM, exim, dovecot or bind services were running in the tests.
- The Cloudflare API was a stand-in written from the API documentation.
- Only MariaDB was used. Oracle MySQL and PostgreSQL were not.

## Disclaimer

Provided as is, without warranty. It runs as root, overwrites accounts on the standby and can change DNS records. Read the dry-run output, keep your regular backups and test a takeover before you need one.
