# Contributing

## Core Team

| Name | GitHub | Role |
|------|--------|------|
| frittlechasm | [@frittlechasm](https://github.com/frittlechasm) | Creator & maintainer |

To be listed here, mention it in your pull request.

## How to Contribute

- Report bugs in an issue with the database version, OS, and the command you ran.
- Request features in an issue describing the use case and proposed behavior.
- Keep changes focused and open a PR against `main`.

For larger changes, open an issue first so the approach can be discussed before implementation.

### Guidelines

- Preserve the current positional-argument CLI unless the change requires otherwise.
- Preserve the `/tmp/tables` snapshot on failed scrapes.
- Prefer simple Bash and the existing shell tools already used by `dbscrape`.
- Run `bash -n` on each changed shell script and `./tests/run.sh` for scrape changes.
- The suite uses a fake `psql`. Check SQL and formatting changes against a disposable PostgreSQL database.
- Keep the [release asset](.github/workflows/release.yml) named `dbscrape`. Both installer and updater use that filename.
- Update `README.md` when behavior or usage changes.
