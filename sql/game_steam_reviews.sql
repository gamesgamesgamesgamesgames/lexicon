-- Table for putSteamReviews and getGame's externalReviews (HAP-674). Run once,
-- before deploying them. Postgres. Idempotent.
--
-- One row per Steam app. The sync's steam-reviews-enrich job fills the review
-- columns daily (Steam's GetItems include_reviews) and the Metacritic columns
-- weekly (Steam's appdetails). Nothing here is written to a repo.

CREATE TABLE IF NOT EXISTS game_steam_reviews (
  steam_id              TEXT PRIMARY KEY,
  review_score_label    TEXT,
  review_score          INTEGER,
  review_count          INTEGER,
  percent_positive      INTEGER,
  reviews_updated_at    TIMESTAMPTZ,
  metacritic_score      INTEGER,
  metacritic_url        TEXT,
  metacritic_updated_at TIMESTAMPTZ
);
