HestiaCP Replication — a replica server for Hestia Control Panel

Version 1.1 (2026-12-28) · Tags: #replica · #replica hestia panel

`hestia-standby-en.sh` turns a second HestiaCP server into a replica of your live one. It runs on the **replica**, pulls from the live server over SSH on a schedule (down to every minute), and moves the work to the replica when the live server fails — by hand with one command, or automatically. The takeover can cover the whole server or only the accounts you choose.

It is a copy made at intervals, not real-time replication and not a cluster: whatever was written on the live server after the last copy is not on the replica when it fails. `status` shows how far behind it is.

> **Nothing is changed on your live server.** The script runs only on the second server (the replica) and only reads from the live one: accounts, files, mail, databases and settings there stay as they are. The one thing added there is the replica's SSH key, once, during setup.
>
> **On the replica, the copied accounts are overwritten.** Cloudflare is separate from both servers: its DNS records are changed only at takeover, and its Under Attack setting only if you use that mode. Each change happens after you say yes, or automatically if you turned that on.

> **Status: tested in a lab, not yet on a production pair.** See "How it was tested" before you rely on it. Try it with one small account first.

## How it works

![How hestia-standby works: normal operation, after a takeover, and what the check does in each situation](docs/how-it-works.svg)

1. The replica logs in to the live server with its own SSH key and copies the accounts on a schedule. The live server is only read from.
2. The copied accounts are ready on the replica, with their cron jobs suspended so nothing runs twice.
3. When you run `takeover`, or when automatic takeover decides to, the cron jobs start on the replica, copying stops, and the Cloudflare records are pointed to it.
4. Nothing switches back by itself. You decide when and in which direction (see "Coming back after an outage").

## Mandatory requirements

Everything in this table is needed. `setup` or the first run stops with a message if one of the first five is missing.

| Requirement | Where | Check it with |
|---|---|---|
| HestiaCP installed, and you are root | both servers | `v-list-sys-info` |
| The same web stack (`WEB_SYSTEM`, `WEB_BACKEND`, `PROXY_SYSTEM`) | both servers | `grep -E 'WEB_|PROXY_SYSTEM' /usr/local/hestia/conf/hestia.conf` |
| SSH access as root with a key, from the replica to the live server | live server | `setup` creates the key and tests it |
| bash 4.4+, `ssh`, `rsync`, `flock`, `gzip`, `sha256sum` | replica | `bash --version` |
| `rsync` | live server | `rsync --version` |
| `mysqldump` or `mariadb-dump`, and the MySQL/MariaDB client on the replica | both servers | without them the databases are not copied |
| The same PHP versions as the sites use | replica | `sync --dry-run` lists what is missing |
| Free disk space for all the data plus one compressed dump per database | replica | `df -h` |

Also needed for **automatic takeover**:

| Requirement | Why |
|---|---|
| The sites go through Cloudflare (proxied, orange cloud) | it is the outside witness that the live server is down, and the switch is made there |
| A Cloudflare API token with Zone → DNS → Edit and Zone → Zone → Read, stored in a root-only file on the replica | to change the records without you |
| Zone → Zone Settings → Edit on the same token | only for Under Attack mode |
| `curl` and `jq` on the replica | to talk to Cloudflare |
| A public IPv4 address on the replica | Cloudflare must be able to reach it |
| A copy schedule (`timer`) and at least one full copy | an old or missing copy blocks the takeover |

Strongly recommended: the same Hestia version on both servers, and the replica in a different data center.

## New in 1.1

- Automatic takeover, for the whole server or only for chosen accounts, from 2 minutes of outage.
- Takeover and return per account, with a numbered picker in the menu.
- Optional takeover on site errors (5xx); detection of a changed page, which stops copying to protect the clean copy.
- Overload check, and Under Attack mode in Cloudflare (automatic if you opt in, or `attack on` / `attack off`).
- Pause before planned maintenance; notices by panel, e-mail or your own command; schedules down to every minute.
- Fixes for problems that were already in 1.0:
  - cron jobs of a suspended account no longer start at takeover;
  - an empty state file (for example after a full disk) no longer aborts the whole run;
  - a setting written with a leading zero, like `08`, no longer breaks the run.

## What it does on every run

For each account (all except the admin account and the ones you exclude):

- **Hestia settings** — web domains, aliases, SSL certificates, DNS zones, mail domains and mailboxes, databases and their users, cron jobs. They are applied on the replica through Hestia's own `v-rebuild-*` commands, so the replica is a normal Hestia account, not a pile of files.
- **Files** — `/home/USER` with rsync (only what changed). `conf/`, `tmp/`, `.cache/` and `web/*/logs/` are left out.
- **Mail** — the Maildir folders, with rsync.
- **MySQL/MariaDB databases** — a full dump per database, downloaded to a file, checked for completeness and only then imported. Databases that were not written to since the last run are not dumped at all.

Things it adjusts on the way:

- Site IP addresses are replaced with the replica's own address (the public one if the server is behind NAT), and the same is done inside the DNS zone records.
- Customer cron jobs are kept **suspended** on the replica, so they never run on two servers. They are switched on at takeover.
- An account suspended on the live server is suspended on the replica too.
- A web template missing on the replica is fetched from the live server.

Nothing is written on the live server. It is only read from.

## What it does not copy

- The admin account and server-wide configuration: PHP versions and extensions, `my.cnf`, firewall, Hestia settings, exim/dovecot/nginx global config.
- PostgreSQL data, and databases on a remote database host.
- Webmail data (Roundcube/SnappyMail address books and preferences).
- PHP sessions (`tmp/`).
- The `.sh` hook script of a web template. Hestia runs it as root, so the script only tells you it exists.

## Quick start

On the replica, as root:

```bash
install -m 700 hestia-standby-en.sh /usr/local/sbin/hestia-standby-en.sh

hestia-standby-en.sh                  # menu with everything below
hestia-standby-en.sh setup            # address of the live server, SSH key, checks
hestia-standby-en.sh sync --dry-run   # shows what would change, changes nothing
hestia-standby-en.sh sync ACCOUNT     # try one account first
hestia-standby-en.sh sync             # then all of them
hestia-standby-en.sh timer 5          # copy every 5 minutes (1 and 2 are allowed too)
hestia-standby-en.sh status           # lag, last good copy per account, problems
hestia-standby-en.sh auto on          # optional: automatic takeover
```

`setup` shows the SSH fingerprint of the live server for you to confirm, creates the key and prints the line to add to `/root/.ssh/authorized_keys` there. It can add the line itself if root password login is allowed; the password is typed into SSH's own prompt and is not stored.

Accounts that already exist on the replica are not overwritten until you agree (`setup` asks, or `sync --adopt ACCOUNT`).

## Commands and options

| Command | What it does |
|---|---|
| *(no command)* | menu; takeover and "back to a copy" ask for the scope and show a numbered account list |
| `setup` | configure the live server, key and addresses |
| `sync [account...]` | one run, all accounts or only the listed ones |
| `status` | role, schedule, lag, automatic takeover state, state per account |
| `timer MIN` / `timer off` | install or remove the copy schedule (1, 2, 3, 4, 5, 6, 10, 12, 15, 20, 30, 60 ... 1440 minutes) |
| `takeover [account...]` | this server takes over: everything, or only the listed accounts |
| `auto on` / `auto off` | turn automatic takeover on (asks questions) or off |
| `auto pause MIN` | pause automatic takeover, e.g. before a planned restart; `0` ends the pause |
| `auto test` | show what the check sees right now; changes nothing |
| `unfreeze` | resume copying that was stopped because a watched page changed |
| `attack on` / `attack off` | turn Cloudflare Under Attack mode on for the zones of the live server, or put the previous setting back; asks first |
| `cf-undo` | revert the last Cloudflare change |
| `standby [account...]` | back to being a copy: everything, or only the listed accounts |

`promote` and `demote` are the same as `takeover` and `standby`.

Options for `sync`: `-n/--dry-run`, `--no-files`, `--no-db`, `--force`, `--allow-deletes`, `--adopt`, `-q/--quiet`.
Options for `takeover` and `cf-undo`: `--cf-token-file FILE`, `--cf-old-ip`, `--cf-new-ip`.

Exit codes of `sync`: `0` all good, `1` notes or failures, `2` the live server cannot be reached, `3` another run is in progress.

## Takeover by hand

```bash
hestia-standby-en.sh takeover             # the whole server
hestia-standby-en.sh takeover shop blog   # only these accounts
```

1. Shows how old the copies are. If the live server still answers, it offers one last copy.
2. Asks for confirmation. Then it stops copying what was taken over and switches those cron jobs on.
3. Optionally updates Cloudflare: it reads your zones with an API token and lists the records that point to the old address. **Nothing is changed until you answer yes to that list** (the default is no). `cf-undo` reverts the change.

With selected accounts, only their sites, mail names and DNS records move. They stop being copied, the other accounts stay copies and keep being updated. On the old server those accounts are still active — suspend them there (`v-suspend-user ACCOUNT`) so cron and mail do not run in two places.

Cloudflare details:

- Token permissions: Zone → DNS → Edit and Zone → Zone → Read. For a takeover by hand the token is typed at a hidden prompt, or comes from `CF_API_TOKEN` or `--cf-token-file`. It is never written to the log and is not accepted on the command line.
- Only records of domains hosted on this server (or of the chosen accounts) are changed: the domain itself, its aliases, `www.`, `ftp.`, `*.`, mail names when the mail domain is here, and TXT records (SPF) that mention the old address. Other subdomains and other domains are listed as "staying".
- Only A and TXT records. AAAA records are not touched.

After a whole-server takeover `sync` refuses to run on this server, so the old server cannot overwrite the new data. An account taken over separately is skipped by `sync` for the same reason.

If you do not use Cloudflare, skip that step and change DNS your own way.

## Automatic takeover

Off until you run `auto on`. Then cron runs a check every minute. The live server counts as **down** only when all three are true at once, without a break, for the time you set (2 to 120 minutes, default 3):

- its SSH port does not answer from the replica,
- its web ports do not answer from the replica,
- Cloudflare reports that it cannot reach its sites (error 521, 522 or 523).

So a broken link between the two servers alone never triggers a takeover, and neither does a replica that has lost its own network.

Before it takes over it also checks that:

- the last full copy is not older than `AUTO_MAX_AGE_MIN`,
- the watched sites actually work **on the replica** (same host name, requested from the replica itself) — at least one of them for an outage, and the affected ones for site errors or a changed page,
- the addresses, accounts and cases are the ones you confirmed in `auto on`.

Then it changes the Cloudflare records without asking, switches the cron jobs on, stops copying and notifies you (Hestia panel, cron mail to root, optional e-mail and your own command, e.g. a Telegram or Slack webhook). It never switches back by itself. When the old server answers again you get one more notice.

`auto on` asks for:

- the scope — the whole server or chosen accounts,
- the file with the Cloudflare token. **For automatic takeover the token has to be stored on the replica**, in a file readable by root only; use a token limited to the zones needed,
- the sites to check through Cloudflare (it proposes some),
- optional cases, both off by default:
  - **site errors** — the server is alive but the sites return 500, 502, 503, 504, 520, 524–526. It takes over only if the same site works on the replica,
  - **a changed page** — see below,
- whether to turn on Cloudflare Under Attack mode by itself on an overload (off by default) — see "Overload and DDoS".

It shows the records that would be changed and turns on only after you answer yes.

Planned restart of the live server: run `auto pause 15` first. An ordinary restart often takes longer than 2–3 minutes and would otherwise look like an outage.

### A changed page (defacement)

For each watched site you can give a text that is always on the page; the page title is proposed. When that text disappears:

- copying from the live server **stops at once**, before the next run can overwrite the replica with the changed content, and you are notified. `sync` itself also checks the pages before it copies;
- if you opted in, and the page on the replica still has the text, the replica takes over after the set time.

Copying stays stopped until you run `unfreeze`.

What this does not do: it sees only a visible change on the watched pages, not hidden malware or a changed database row elsewhere. A replica shares the code and passwords of the live site, so it can be attacked the same way.

### Overload and DDoS

- An attack on the IP address of the live server: it becomes unreachable, the replica takes over, and the attack stays on the old address.
- An attack through Cloudflare on the site name: the traffic follows the site to the replica, so a takeover does not help. That has to be stopped at Cloudflare (Under Attack mode, WAF, rate limiting).
- For that reason, when the live server is alive but its sites fail and its load is very high (load of at least 8 and above 3× the cores, or 2000+ open web connections, read over SSH), it does **not** take over automatically. It notifies you, or turns on Under Attack mode if you opted in.

**Under Attack mode by itself.** If you say yes to it in `auto on`, then on such an overload, after the same set time, the script turns on Under Attack mode in Cloudflare for the zones that point to the live server through Cloudflare. It remembers the previous setting of each zone and notifies you.

- The token also needs Zone → Zone Settings → Edit. `auto on` checks this by writing one zone's current value back to it.
- The mode applies to the whole zone. Every visitor passes a browser check, and automated requests (APIs, payment callbacks, external cron) stop getting through.
- **It is not turned off by itself.** Run `attack off` when the attack is over; you get a reminder once a day. A setting you changed by hand in Cloudflare in the meantime is left alone.
- **While it is on there is no automatic takeover and no check of the pages**, because the replica sees only Cloudflare's challenge. If you turn the mode off in Cloudflare itself, the script notices within about 5 minutes and resumes.
- It cannot tell an attack from an ordinary traffic peak or a runaway process: it only sees failing sites plus high load or many connections. It reads the load over SSH, so if the server is too overloaded to answer SSH, the mode is not turned on.
- It does nothing against an attack aimed directly at the server's IP address, which bypasses Cloudflare.

## Coming back after an outage

The old server comes back with stale data. Do not point DNS straight back to it.

1. Put the same script on the old server and run `setup` there with the address of the server that is live now. It becomes the replica.
2. Run `sync --adopt`. Anything that exists only on the old server (for example a site created just before the outage) is listed and is **not deleted** until you run `sync --allow-deletes ACCOUNT`.
3. If you want the work back on the old server: `takeover` on it, then `standby` on the other one. Both also work per account.

## Updating Hestia

The script, its settings and its schedules live outside the Hestia folder, so an update does not remove them. A Hestia update of a real pair has not been tested.

1. On the replica: `auto pause 60` and `timer off`.
2. Update the replica first and check that its panel opens.
3. Update the live server and check the sites.
4. On the replica: `sync --dry-run`, then `sync` and `status`.
5. Turn the schedule back on (`timer 5`, or your interval) and end the pause with `auto pause 0`.

Turn Hestia's automatic updates off on both servers (`v-delete-cron-hestia-autoupdate`), so they do not update at different times without a pause.

## Safeguards

- A dump is imported only after it has arrived complete. A broken or cut dump leaves the replica database untouched.
- If a site or mail folder is missing on the live server (failed disk, empty mount), the files on the replica are not touched.
- More than `MAX_OBJ_DELETE` (3) domains/databases missing at once are not deleted without `--allow-deletes`.
- At most `MAX_DELETE` (20000) files are deleted per account per run; the rest follow on later runs.
- After new settings are applied the web server config is tested. If the test fails, the previous settings are restored.
- A lock prevents overlapping runs. On scheduled runs the same problem is reported once, not every time.
- While an automatic takeover waits for another run to finish, it checks the live server again before it changes anything.
- A page that arrives cut off is not treated as a changed page. Minutes in which nothing can be seen are not counted as an outage.
- An account suspended on the live server stays suspended at takeover, cron jobs included.
- The script refuses to run if the configured live server is this same machine, or if its SSH fingerprint has changed.
- Automatic takeover cannot be switched on by editing the settings file or by an environment variable; only `auto on` does it, and only for the addresses, accounts and cases confirmed there.

## Settings

`/etc/hestia-standby.conf` is written by `setup` and `auto on` and can be edited. It holds no passwords or tokens — only the path to the token file.

| Key | Default | Meaning |
|---|---|---|
| `SRC_HOST`, `SRC_PORT`, `SRC_KEY` | – / 22 / `/root/.ssh/hestia-standby_ed25519` | the live server and the key |
| `SRC_PUBLIC_IP` | – | public address of the live server (what Cloudflare points to) |
| `DST_IP` | first Hestia IP | address of this server the sites are bound to |
| `DST_PUBLIC_IP` | from Hestia | public address of this server (what Cloudflare will point to) |
| `EXCLUDE_USERS`, `ONLY_USERS` | empty | accounts to skip / the only accounts to copy |
| `SYNC_MAIL` | `yes` | copy mailboxes |
| `EXTRA_EXCLUDES` | empty | more paths under `/home/USER` to skip |
| `MAX_DELETE`, `MAX_OBJ_DELETE` | 20000 / 3 | deletion limits |
| `BWLIMIT` | 0 | rsync speed limit, KB/s |
| `DB_MIN_INTERVAL` | 0 | check databases at most once in this many minutes |
| `DB_QUICK_CHECK` | `yes` | skip the dump of unchanged databases |
| `DB_FORCE_HOURS` | 24 | full dump at least this often |
| `KEEP_DUMPS` | `yes` | keep the last dump of every database on the replica |
| `CF_TOKEN_FILE` | empty | file with the Cloudflare token (root only) |
| `AUTO_TAKEOVER` | `no` | set by `auto on` / `auto off` |
| `AUTO_AFTER_MIN` | 3 | minutes without an answer before taking over (from 2) |
| `AUTO_MAX_AGE_MIN` | 180 | no automatic takeover if the last full copy is older |
| `AUTO_USERS` | empty | take over only these accounts; empty = the whole server |
| `AUTO_PROBES` | – | sites checked through Cloudflare (`site` or `site/path`) |
| `AUTO_WEB_PORTS` | `80 443` | web ports of the live server checked directly |
| `AUTO_ON_ERROR`, `AUTO_ON_CHANGE` | `no` | also take over on site errors / on a changed page |
| `AUTO_UAM` | `no` | turn on Under Attack mode on an overload; set by `auto on` |
| `NOTIFY_EMAIL`, `NOTIFY_CMD` | empty | where the notices go; the command gets the title in `$1` and the text in `$2` |

Other files: state in `/var/lib/hestia-standby`, log in `/var/log/hestia-standby.log`, schedules in `/etc/cron.d/hestia-standby` and `/etc/cron.d/hestia-standby-watch`.

## Limitations

- The replica is behind by the schedule interval. Whatever was written after the last copy is lost at takeover. Mail delivered to the old server in that window stays there.
- Databases are copied as full dumps. With a schedule of 1–2 minutes every changed database is dumped each time; for large, busy databases set `DB_MIN_INTERVAL`.
- Automatic takeover needs the sites behind Cloudflare with the orange cloud. With Always Online a site can look alive while it is down; a site behind a bot challenge cannot be used as a check.
- A site whose home page is a redirect cannot be used as a check; give a path that returns 200, e.g. `example.com/robots.txt`.
- A network outage of the live server looks the same as a dead server. It may still be running when the replica takes over; its data is then stale.
- The key gives the replica root access to the live server. Restrict it with `from="REPLICA_IP"` in `authorized_keys`; `setup` prints the exact text.
- If both servers upload nightly Hestia backups to the same remote storage, the archives will mix. Give the replica its own folder or disable its backups.
- Let's Encrypt renewals on the replica cannot succeed while DNS points elsewhere. Certificates are copied from the live server on every change instead.
- Changes made by hand on the replica are overwritten. If you edit a replica database yourself, run `sync --force`.

## How it was tested

- **Lab rig, 434 automated checks**, run against this English edition and the original edition: two server trees with real OpenSSH, rsync and two MariaDB 10.11 instances. Covered: first copy, changed/new/deleted files and mail, changed rows, tables, views and sequences, new and deleted domains and databases, broken and cut dumps, a connection dropped mid-run, rollback of bad settings, suspended accounts, IDN domains, NAT, a cron-like environment, takeover by hand, Cloudflare change and undo, the full cycle of failing over and coming back; automatic takeover (real outage, broken link only, isolated replica, stale copy, rejected or read-only token, partial Cloudflare failure, concurrent runs), takeover and return per account, the picker menu, pause, the 2-minute threshold, site errors, a changed page and the stopped copying, an overloaded live server, Under Attack mode (automatic, by hand, missing permission, partial failure, changed by hand in Cloudflare).
- The check of a site on the replica itself was also run against a small real HTTPS server with a self-signed certificate.
- **Second line-by-line review** of the whole script: every problem found was fixed. The 11 checks written for them were also run against the previous build: nine failed there, and the other two cover behaviour that did not change.
- **Hestia's own scripts** from the Hestia git repository (development branch, 1.11.0~alpha, December 2026) were executed in a sandbox with version 1.0 of this script driving them: creating an account from copied settings (system user and password hash), nginx vhosts, PHP-FPM pools, database and database user, cron, deleting a domain, suspend and unsuspend.
- The check that reads a site through Cloudflare (status, headers, and looking for a text in a compressed page) was run against a public site that sits behind Cloudflare, to confirm it reads real responses.

Not done:

- No run on a production pair of Hestia servers, and none on a stable Hestia release (1.9.x).
- No real nginx, PHP-FPM, exim, dovecot or bind services were running in the tests.
- The Cloudflare API, including the Under Attack setting, and the 52x/5xx error answers were stand-ins written from the documentation. In the full takeover scenarios the "site as served by the replica itself" was a stand-in too. No real outage, attack or defacement was involved.
- Only MariaDB was used. Oracle MySQL and PostgreSQL were not.

## Disclaimer

Provided as is, without warranty. It runs as root, overwrites accounts on the replica and can change DNS records and the Cloudflare security level — in automatic mode, without asking. Read the dry-run output, keep your regular backups and test a takeover before you need one.
