# dbscrape

`dbscrape` writes a local snapshot of PostgreSQL table and column metadata under `/tmp/tables`.

## Install

Requires Bash 3.2 or newer, `curl`, Perl, and the PostgreSQL `psql` client.

```bash
curl -fsSL https://raw.githubusercontent.com/frittlechasm/dbscrape/main/install.sh | bash
```

The installer places `dbscrape` in `$HOME/.local/bin`, which must be on `PATH`.
Upgrade an installed copy to the latest release with:

```bash
dbscrape update
```

The installer accepts `--source` for a local file or URL. From a reviewed checkout, run `bash install.sh --source ./dbscrape`.
For unattended installs, `DBSCRAPE_INSTALL_SOURCE` overrides `DBSCRAPE_INSTALL_URL`. An explicit `--source` takes precedence.

`dbscrape update` downloads the release asset unless `DBSCRAPE_UPDATE_URL` overrides it.
It follows symlinks and replaces the target file, so avoid running it on a link into a working checkout.

To choose another directory:

```bash
curl -fsSL https://raw.githubusercontent.com/frittlechasm/dbscrape/main/install.sh \
  | bash -s -- --bin-dir "$HOME/bin"
```

To uninstall, remove the installed executable:

```bash
rm "$HOME/.local/bin/dbscrape"
```

### Verify a release before installing

The installer and `dbscrape update` do not check provenance. To verify the script manually, run these commands
in an empty directory with an authenticated GitHub CLI. They check that the download matches the attestation
from the release workflow for the selected tag. Releases through `v0.1.2` predate attestations and will fail this check.

```bash
repo=frittlechasm/dbscrape
tag=$(gh release view --repo "$repo" --json tagName --jq .tagName) &&
  gh release download "$tag" --repo "$repo" --pattern dbscrape &&
  gh attestation verify ./dbscrape --repo "$repo" \
    --signer-workflow "$repo/.github/workflows/release.yml" \
    --source-ref "refs/tags/$tag"
```

Only after verification succeeds, install that same file with `install -m 0755 ./dbscrape "$HOME/.local/bin/dbscrape"`.
Create the directory first with `mkdir -p "$HOME/.local/bin"` if needed.

## Usage

```bash
dbscrape <username> <host[:port]> <database>
dbscrape update
```

For automation, use libpq's `PGPASSFILE` or `~/.pgpass` with mode `0600`:

```bash
PGPASSFILE="$HOME/.config/dbscrape/pgpass" dbscrape app_user db.example.com app_database
```

See the [libpq password-file format](https://www.postgresql.org/docs/current/libpq-pgpass.html).
With terminal input and neither `PGPASSFILE` nor `PGPASSWORD` set, the script prompts without echoing.
Leave the prompt empty to use existing libpq credentials.
Legacy `PGPASSWORD` input remains supported. It is removed from child environments and copied to a private, temporary passfile,
which is deleted on exit. Prefer a passfile to avoid exposing the initial process environment. Password input cannot contain line breaks.
Compatibility: an explicit `passfile=` in conninfo or a service now takes precedence over legacy `PGPASSWORD` or prompted input.
To use a different password, update that explicit passfile or remove its setting.

TCP connections default to `sslmode=verify-full`. Configure a trusted CA with `PGSSLROOTCERT` or `~/.postgresql/root.crt`.
Explicit `PGSSLMODE`, connection-string settings, and service-file settings retain libpq's precedence.
For a local server without TLS, opt out explicitly with `PGSSLMODE=disable`. Unix-domain socket connections do not use TLS.
The default requires an SSL-capable libpq build. Builds without SSL need `PGSSLMODE=disable`, including for Unix-domain sockets.
See [libpq SSL configuration](https://www.postgresql.org/docs/current/libpq-ssl.html).

Bracketed IPv6 hosts are supported, for example `[::1]:5433`.

## Output

A successful scrape replaces `/tmp/tables` with a fresh snapshot:

```text
/tmp/tables/
├── tables.txt
├── table-paths.jsonl
├── users/
│   ├── columns.txt
│   └── full-details.txt
└── audit.events/
    ├── columns.txt
    └── full-details.txt
```

- `tables.txt` lists schema-qualified table names.
- `table-paths.jsonl` maps output directories to exact PostgreSQL identifiers.
- `columns.txt` lists columns in their defined order.
- `full-details.txt` contains the output of `psql`'s `\d` command.

## Supported tables and names

`dbscrape` includes ordinary, non-partition tables from user schemas. It excludes views, materialized views, foreign tables, partitioned tables,
partitions, `information_schema`, and PostgreSQL-managed schemas.

Folder names are lowercase and portable:

- `Order Items` becomes `order-items`.
- `path/table` becomes `path-table`.
- `100% done` becomes `100%-done`.
- `café` becomes `cafe`.

Tables in `public` use `<table>`. Other schemas use `<schema>.<table>`. If normalized names collide, each directory receives a stable hash suffix. Use
`table-paths.jsonl` to recover the exact schema and table names.

## Run behavior

- Requires the usual sticky-bit protection on `/tmp`. Publication uses Perl's core exact-path `rename` and verifies the moved inode.
- Scrapes up to five tables concurrently.
- Uses one discovery connection and up to five scrape connections, each reused for its share of tables.
- Keeps the previous snapshot if discovery or scraping fails.
- Verifies the published directory's identity before deleting the previous snapshot.
  If publication fails, dbscrape attempts exact-path restoration. If another entry blocks restoration, the previous snapshot stays in a private
  backup and its recovery path is printed. Resolve the conflicting `/tmp/tables` entry before recovering the backup.
- Refuses to replace `/tmp/tables` when it is a symbolic link or is not owned by the current user.

## Development

Run the local behavior suite:

```bash
./tests/run.sh
```

The suite checks credentials, TLS, identifier decoding, output paths, the five-worker limit, snapshot recovery, and self-updates.
It runs a sandboxed copy of the CLI with a fake `psql` and leaves the real `/tmp/tables` untouched.
The fake supplies precomputed table records. Verify SQL and `psql` formatting changes against a real PostgreSQL database.
