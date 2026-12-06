-- Optional indexes for the games.gamesgamesgamesgames.community.* queries.
-- Postgres. Idempotent. Run by hand, outside a transaction (CONCURRENTLY).
--
-- The queries work without these. They match Postgame and Popfeed records by
-- IGDB id, and rating and is/not records by subject uri, so without an index
-- every game page view scans that collection. Postgame records are a user's
-- whole game library, so that collection grows fastest.
--
-- Composite rather than partial: the handlers bind the collection as a
-- parameter, and a partial index's WHERE can't be proven from a parameter in a
-- generic plan.

CREATE INDEX CONCURRENTLY IF NOT EXISTS happyview_records_game_igdb_id
  ON happyview_records (collection, (record::jsonb->'game'->>'igdbId'));

CREATE INDEX CONCURRENTLY IF NOT EXISTS happyview_records_game_identifiers_aturi
  ON happyview_records (collection, (record::jsonb->'game'->'identifiers'->>'atUri'));

CREATE INDEX CONCURRENTLY IF NOT EXISTS happyview_records_identifiers_igdb_id
  ON happyview_records (collection, (record::jsonb->'identifiers'->>'igdbId'));

CREATE INDEX CONCURRENTLY IF NOT EXISTS happyview_records_subject_uri
  ON happyview_records (collection, (record::jsonb->'subject'->>'uri'));
