-- Upserts Steam review summaries and Metacritic scores into game_steam_reviews,
-- keyed by Steam app ID. The handler creates the table on first use, like
-- createVerificationRequest does, so deploying needs no manual SQL step. getGame reads them back
-- as externalReviews. Admins and MAINTENANCE_DIDS only, like putPopularity. Called by the sync's
-- steam-reviews-enrich job (HAP-674).
--
-- Each entry may carry `reviews`, `metacritic`, or both. A part left out keeps
-- its stored value; `metacritic = {}` clears the stored score. Invalid parts
-- are skipped, so one bad entry doesn't fail the batch.

local function did_set(raw)
  local dids = {}
  for did in (raw or ""):gmatch("[^,]+") do
    dids[did:match("^%s*(.-)%s*$")] = true
  end
  return dids
end

-- Admins, plus the scheduled sync account in MAINTENANCE_DIDS, which runs the
-- nightly enrich jobs (as syncWikidata allows it to queue a sync).
local function may_write(did)
  return did_set(env.ADMIN_DIDS)[did] == true or did_set(env.MAINTENANCE_DIDS)[did] == true
end

local function is_int(value, min, max)
  return type(value) == "number" and value == math.floor(value)
    and value >= min and (max == nil or value <= max)
end

local function valid_steam_id(id)
  return type(id) == "string" and #id <= 256 and id:match("^%d+$") ~= nil
end

-- Only https links to metacritic.com reach the game page.
local function valid_metacritic_url(url)
  if type(url) ~= "string" or #url > 512 then return false end
  return url:match("^https://www%.metacritic%.com/") ~= nil
    or url:match("^https://metacritic%.com/") ~= nil
end

local function valid_reviews(r)
  return type(r) == "table"
    and type(r.scoreLabel) == "string" and r.scoreLabel ~= "" and #r.scoreLabel <= 64
    and is_int(r.score, 1, 9)
    and is_int(r.count, 1)
    and is_int(r.percentPositive, 0, 100)
end

-- One row per Steam app. The sync's steam-reviews-enrich job fills the review
-- columns daily and the Metacritic columns weekly. Idempotent.
local CREATE_TABLE = [[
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
  )
]]

function handle()
  if not may_write(caller_did) then
    error("unauthorized: only admins can update review data")
  end

  db.raw(CREATE_TABLE, {})

  if not input.games or #input.games == 0 then
    return { upserted = 0 }
  end

  local count = 0
  for _, game in ipairs(input.games) do
    if valid_steam_id(game.steamId) then
      local wrote = false

      if valid_reviews(game.reviews) then
        local r = game.reviews
        db.raw(
          "INSERT INTO game_steam_reviews (steam_id, review_score_label, review_score, review_count, percent_positive, reviews_updated_at) " ..
          "VALUES ($1, $2, $3, $4, $5, NOW()) " ..
          "ON CONFLICT (steam_id) DO UPDATE SET review_score_label = $2, review_score = $3, review_count = $4, percent_positive = $5, reviews_updated_at = NOW()",
          { game.steamId, r.scoreLabel, r.score, r.count, r.percentPositive }
        )
        wrote = true
      end

      local mc = game.metacritic
      if type(mc) == "table" then
        -- A score without a usable link (or the reverse) is stored as no score.
        -- The clear is its own statement because a nil bind would end the
        -- bind list early.
        if is_int(mc.score, 1, 100) and valid_metacritic_url(mc.url) then
          db.raw(
            "INSERT INTO game_steam_reviews (steam_id, metacritic_score, metacritic_url, metacritic_updated_at) " ..
            "VALUES ($1, $2, $3, NOW()) " ..
            "ON CONFLICT (steam_id) DO UPDATE SET metacritic_score = $2, metacritic_url = $3, metacritic_updated_at = NOW()",
            { game.steamId, mc.score, mc.url }
          )
        else
          db.raw(
            "INSERT INTO game_steam_reviews (steam_id, metacritic_updated_at) VALUES ($1, NOW()) " ..
            "ON CONFLICT (steam_id) DO UPDATE SET metacritic_score = NULL, metacritic_url = NULL, metacritic_updated_at = NOW()",
            { game.steamId }
          )
        end
        wrote = true
      end

      if wrote then count = count + 1 end
    end
  end

  return { upserted = count }
end
