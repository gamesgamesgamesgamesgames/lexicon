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

`out/v3/CONVERSION.md` lists every codemod note and the files still marked.

## Layout

| v2 | v3 |
| --- | --- |
| `src/lexicons/<nsid>.json` | the same |
| `src/scripts/<nsid>.lua` for a query or procedure | `src/lexicons/<nsid>.lua` |
| `src/scripts/<nsid>.lua` for a record | `src/lexicons/<nsid>.index.lua` (v2 deployed it as `record.index:<nsid>`) |
| `src/jobs/<type>.lua` | the same, as `job.run:<type>` |

## Patches

Each `patches/NNNN-<what>.patch` is a `git diff` against `out/v3/` as the steps before it leave it, applied in name order. To add one: run the script, edit `out/v3/`, then `git -C out/v3 diff` (after a `git init` and a commit of the generated tree) into the next number.
