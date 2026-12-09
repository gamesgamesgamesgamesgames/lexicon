# HappyView v3 conversion (HAP-708)

`convert.ts` rebuilds this repo as a HappyView v3 project in `out/v3/` (ignored by git). Production still runs HappyView 2.17 from `main`, so the v3 project isn't kept by hand: rerun the script on the latest `main`, and keep hand-written fixes as patches in `patches/`.

## Run it

You need HappyView's `happyview-codemod` and `happyview` binaries, and the Lua interpreter plugin, from `gamesgamesgamesgamesgames/happyview` (`beta`):

```sh
# in a happyview checkout
cargo build --bin happyview-codemod --bin happyview
bash scripts/fetch-lua-plugin.sh

# here
bun scripts/v3/convert.ts --codemod <happyview>/target/debug/happyview-codemod
<happyview>/target/debug/happyview check out/v3 --plugin <happyview>/tests/fixtures/lua-plugin
```

`out/v3/CONVERSION.md` lists every codemod note, the files still marked, and where each `sql.raw` call runs.

## Layout

| v2 | v3 |
| --- | --- |
| `src/lexicons/<nsid>.json` | the same |
| `src/scripts/<nsid>.lua` for a query or procedure | `src/lexicons/<nsid>.lua` |
| `src/scripts/<nsid>.lua` for a record | `src/lexicons/<nsid>.index.lua` (v2 deployed it as `record.index:<nsid>`) |
| `src/jobs/<type>.lua` | the same, as `job.run:<type>` |

## SQL

A v3 tenant has two databases. A read that touches only the record views (`happyview_records`, `happyview_record_refs`, `happyview_records_by_collection`) runs on the network store, which is Postgres, so `sql.ts` leaves its SQL alone. Everything else, meaning Cartridge's own tables and every write, runs on the tenant's SQLite, so `sql.ts` rewrites that SQL for SQLite: `$N` placeholders, `NOW()`, `ILIKE`, casts and `EXTRACT(EPOCH ...)`. HappyView refuses a read that mixes the two, and a write sees only local rows; `patches/0001` and `0002` split the calls that did either. `patches/0003` pauses claims until they move to Atmosphere Groups (HAP-709). Reads of `happyview_jobs` move to `happyview.jobs`.

Cartridge's own tables (`slugs`, `external_ids`, `stats_cache` and the rest) aren't created by these scripts. The tenant needs them created, and their rows copied, before the move.

## Patches

Each `patches/NNNN-<what>.patch` is a `git diff` against `out/v3/` as the steps before it leave it, applied in name order with `patch -p1`. To add one: run the script, edit `out/v3/`, then `git -C out/v3 diff` (after a `git init` and a commit of the generated tree) into the next number.
