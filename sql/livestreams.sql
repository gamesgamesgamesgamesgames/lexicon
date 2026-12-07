-- Optional index for games.gamesgamesgamesgames.getLiveStreams.
-- Postgres. Idempotent. Run by hand, outside a transaction (CONCURRENTLY).
--
-- The query works without it. It matches place.stream.livestream records by
-- the game uri in their activity and a lastSeenAt cutoff, so without an index
-- every game page view scans the whole collection, which keeps every stream
-- anyone has ever run.
--
-- Composite rather than partial, for the same reason as community_ratings.sql:
-- the handler binds the collection as a parameter.

CREATE INDEX CONCURRENTLY IF NOT EXISTS happyview_records_activity_uri_last_seen
  ON happyview_records (
    collection,
    (record::jsonb->'activity'->>'uri'),
    (record::jsonb->>'lastSeenAt')
  );
