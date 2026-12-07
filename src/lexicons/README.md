# Lexicons

Two kinds of schema live here.

**Published.** `games/gamesgamesgamesgames/` and `dev/cartridge/` are namespaces this repo is the authority for. On a merge to `main`, CI publishes them as `com.atproto.lexicon.schema` records, and deploys them to HappyView.

**Index-only.** Every other directory holds another authority's schemas. They are here only so HappyView indexes those records; nothing here ever publishes them or sets DNS for them.

| Directory | Authority |
| --- | --- |
| `at/isnot/` | is/not |
| `at/postgame/` | Postgame |
| `community/lexicon/rating/` | Lexicon Community ratings proposal (not yet published by its authority) |
| `garden/lexicon/avid-antelope-359377/` | The same proposal's Lexicon Garden test namespace |
| `place/stream/` | Streamplace (MIT), from `lexicons/place/stream/` in streamplace/streamplace |
| `social/popfeed/` | Popfeed |

Copy these from their authority without edits, so the index validates records as their own apps write them. `scripts/publish-lexicons.sh` refuses any schema outside the owned namespaces, and CI runs its `--check` mode on the publish paths.
