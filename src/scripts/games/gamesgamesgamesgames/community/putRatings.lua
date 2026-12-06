-- >>> generated from src/shared/community_ratings.lua — do not edit
-- Community ratings: native Cartridge ratings, Postgame and Popfeed ratings,
-- and is/not adjectives for a game.
--
-- THIS FILE IS A SOURCE, NOT A HANDLER. `bun run generate:shared` inlines it
-- into every handler that marks a slot for it. Do not edit the copies.
--
-- Declarations only: no `return`, no `function handle()`. Reads the handler
-- globals `db`, `json` and `env`.

-- Every NSID the feature reads or writes, in one place. The ratings lexicon is
-- still a proposal (Tynan Purdy's, on the Atmosphere forum): if it lands under
-- another name, this table is the only code to change.
local CR_NSID = {
  game = "games.gamesgamesgamesgames.game",
  scale = "community.lexicon.rating.scale",
  prompt = "community.lexicon.rating.prompt",
  rate = "community.lexicon.rating.rate",
  isnot = "at.isnot.review",
  postgame = "at.postgame.game",
  popfeed = "social.popfeed.feed.review",
}

local CR_SUBJECT_URI_TYPE = CR_NSID.rate .. "#subjectUri"
local CR_INTERVAL_VALUE_TYPE = CR_NSID.scale .. "#intervalValue"

-- Every namespace the ratings proposal is written under. Cartridge writes
-- CR_NSID's; Tynan's own test app writes the Lexicon Garden one. Both are
-- read, so a rating counts whichever name its app used. The schemas are the
-- same apart from the NSID.
local CR_RATING_NAMESPACES = { "community.lexicon.rating", "garden.lexicon.avid-antelope-359377" }

local CR_RATE_COLLECTIONS = {}
local CR_INTERVAL_VALUE_TYPES = {}
for _, ns in ipairs(CR_RATING_NAMESPACES) do
  table.insert(CR_RATE_COLLECTIONS, ns .. ".rate")
  CR_INTERVAL_VALUE_TYPES[ns .. ".scale#intervalValue"] = true
end

-- Cartridge's own scale: 1 = half a star, 10 = five stars. Postgame and
-- Popfeed store stars x 2 as well, so all three sources share it.
local CR_SCALE = { min = 1, max = 10 }

-- Cartridge's prompts, in display order. `overall` marks the prompt whose
-- ratings feed the combined community score.
--
-- Each prompt is a record in Cartridge's repo, and its at-uri differs per
-- HappyView instance, so the uris come from the environment rather than from
-- here: CARTRIDGE_RATING_PROMPTS="overall=at://…,gameplay=at://…". A uri may
-- name a prompt in either rating namespace (CR_RATING_NAMESPACES). A prompt
-- with no uri is neither offered nor counted, so an instance without the
-- variable still serves Postgame and Popfeed scores.
local CR_PROMPTS = {
  { key = "overall", label = "Overall", overall = true },
  { key = "gameplay", label = "Gameplay" },
  { key = "story", label = "Story" },
  { key = "visuals", label = "Visuals" },
  { key = "audio", label = "Audio" },
}

-- The sources of the combined score, in order of preference: when one person
-- rated a game in more than one place, the first source here wins, so nobody
-- counts twice.
local CR_SOURCES = { "cartridge", "postgame", "popfeed" }

-- Upper bounds on rows read per source, so one popular game can't turn a page
-- view into an unbounded scan.
local CR_ROW_LIMIT = 10000
local CR_ISNOT_ROW_LIMIT = 2000

--- The configured prompts that have a record, in display order.
local function cr_active_prompts()
  local uris = {}
  local raw = type(env) == "table" and env.CARTRIDGE_RATING_PROMPTS or ""
  for pair in tostring(raw):gmatch("[^,]+") do
    local key, uri = pair:match("^%s*([%w_-]+)%s*=%s*(at://%S+)%s*$")
    if key then uris[key] = uri end
  end

  local out = {}
  for _, prompt in ipairs(CR_PROMPTS) do
    if uris[prompt.key] then
      table.insert(out, {
        key = prompt.key,
        label = prompt.label,
        overall = prompt.overall,
        uri = uris[prompt.key],
      })
    end
  end
  return out
end

--- The active prompt with this uri, or nil.
local function cr_prompt_by_uri(uri)
  for _, prompt in ipairs(cr_active_prompts()) do
    if prompt.uri == uri then return prompt end
  end
  return nil
end

--- The prompt whose ratings feed the combined score, or nil.
local function cr_overall_prompt()
  for _, prompt in ipairs(cr_active_prompts()) do
    if prompt.overall then return prompt end
  end
  return nil
end

--- Decode a value db.raw may hand back either as JSON text or as a table.
local function cr_decode(value)
  if type(value) == "string" then
    local ok, decoded = pcall(json.decode, value)
    if ok then return decoded end
    return nil
  end
  return value
end

--- True when `value` is a whole number on Cartridge's 1-10 scale.
local function cr_valid_value(value)
  return type(value) == "number" and value == math.floor(value)
    and value >= CR_SCALE.min and value <= CR_SCALE.max
end

--- A source's raw rating on the shared 1-10 scale, or nil when it isn't a
-- rating at all. Popfeed writes 0 for a review without stars, so 0 is
-- "unrated" there, not a score.
local function cr_normalise(source, raw)
  local value = tonumber(raw)
  if value == nil then return nil end
  if source == "popfeed" and value == 0 then return nil end
  if not cr_valid_value(value) then return nil end
  return value
end

--- The game's IGDB id as the string Postgame and Popfeed are matched on, or
-- nil. Postgame stores it as an integer, Popfeed and our game records as a
-- string; the queries compare text, so both meet here.
local function cr_igdb_id(game)
  local ids = type(game) == "table" and game.externalIds
  local raw = type(ids) == "table" and ids.igdb
  if raw == nil then return nil end
  local id = tostring(raw):match("^%s*(%d+)%s*$")
  if not id or tonumber(id) == 0 then return nil end
  return tostring(tonumber(id))
end

--- Keep each DID's latest row. `rows` carry `did`, `value` and `ts` (an ISO
-- datetime, which sorts as text). Rows without a usable value are dropped
-- before choosing, so an unrated replay doesn't hide an earlier rating.
local function cr_latest_per_did(rows)
  local best = {}
  for _, row in ipairs(rows or {}) do
    if row.did and row.value ~= nil then
      local current = best[row.did]
      if not current or (row.ts or "") > (current.ts or "") then
        best[row.did] = row
      end
    end
  end
  return best
end

--- Count and mean of a DID-keyed table of rows.
local function cr_summarise(by_did)
  local count, total = 0, 0
  for _, row in pairs(by_did) do
    count = count + 1
    total = total + row.value
  end
  if count == 0 then return { count = 0 } end
  return { count = count, average = total / count }
end

--- An average as the response carries it: text with one decimal place, since
-- lexicons have no float type.
local function cr_round(value)
  if value == nil then return nil end
  return string.format("%.1f", math.floor(value * 10 + 0.5) / 10)
end

--- Combine per-source DID-keyed rows into the community score.
--
-- `per_source` maps a source name to its DID-keyed rows (cr_latest_per_did).
-- Each source is summarised on its own, then every DID counts once in the
-- combined score, taking its rating from the first source in CR_SOURCES.
local function cr_combine(per_source)
  local sources = {}
  local seen = {}
  local count, total = 0, 0

  for _, name in ipairs(CR_SOURCES) do
    local rows = per_source[name] or {}
    local summary = cr_summarise(rows)
    table.insert(sources, {
      source = name,
      count = summary.count,
      average = cr_round(summary.average),
    })

    local dids = {}
    for did in pairs(rows) do table.insert(dids, did) end
    table.sort(dids)
    for _, did in ipairs(dids) do
      if not seen[did] then
        seen[did] = true
        count = count + 1
        total = total + rows[did].value
      end
    end
  end

  local score = { count = count }
  if count > 0 then score.average = cr_round(total / count) end
  return { score = score, sources = sources }
end

--- The game's at-uri from a rate or is/not subject, whichever union member
-- carries it (#subjectUri or a strongRef both have `uri`).
local function cr_subject_uri(subject)
  if type(subject) ~= "table" then return nil end
  if type(subject.uri) ~= "string" then return nil end
  return subject.uri
end

--- Native rows for one game: { did, prompt, value, ts } for valid ratings on
-- an active prompt.
local function cr_native_rows(game_uri)
  local rows = db.raw(
    "SELECT did, CAST(record AS TEXT) AS record FROM happyview_records " ..
    "WHERE collection IN ($1, $2) AND record::jsonb->'subject'->>'uri' = $3 LIMIT " .. CR_ROW_LIMIT,
    { CR_RATE_COLLECTIONS[1], CR_RATE_COLLECTIONS[2], game_uri }
  ) or {}

  local out = {}
  for _, row in ipairs(rows) do
    local rec = cr_decode(row.record)
    if type(rec) == "table" and cr_subject_uri(rec.subject) == game_uri then
      local prompt_uri = type(rec.prompt) == "table" and rec.prompt.uri or nil
      local value = type(rec.value) == "table" and rec.value or nil
      -- A rating is only valid on the prompt's scale: our prompts are all on
      -- the 1-10 interval scale, so anything else is dropped, not coerced.
      if cr_prompt_by_uri(prompt_uri) and value
        and CR_INTERVAL_VALUE_TYPES[value["$type"]]
        and cr_valid_value(value.value) then
        table.insert(out, {
          did = row.did,
          prompt = prompt_uri,
          value = value.value,
          ts = rec.createdAt,
        })
      end
    end
  end
  return out
end

--- Postgame rows for one game, matched by IGDB id or by an atUri naming the
-- game. Returns { did, value, ts }.
local function cr_postgame_rows(game_uri, igdb_id)
  local sql = "SELECT did, record::jsonb->>'rating' AS rating, " ..
    "COALESCE(record::jsonb->>'updatedAt', record::jsonb->>'createdAt') AS ts " ..
    "FROM happyview_records WHERE collection = $1 AND record::jsonb->>'rating' IS NOT NULL AND ("
  local binds = { CR_NSID.postgame, game_uri }
  sql = sql .. "record::jsonb->'game'->'identifiers'->>'atUri' = $2"
  if igdb_id then
    table.insert(binds, igdb_id)
    sql = sql .. " OR record::jsonb->'game'->>'igdbId' = $3"
  end
  sql = sql .. ") LIMIT " .. CR_ROW_LIMIT

  local out = {}
  for _, row in ipairs(db.raw(sql, binds) or {}) do
    local value = cr_normalise("postgame", row.rating)
    if value then
      table.insert(out, { did = row.did, value = value, ts = row.ts })
    end
  end
  return out
end

--- Popfeed rows for one game, matched by IGDB id. Returns { did, value, ts }.
local function cr_popfeed_rows(igdb_id)
  if not igdb_id then return {} end
  local rows = db.raw(
    "SELECT did, record::jsonb->>'rating' AS rating, record::jsonb->>'createdAt' AS ts " ..
    "FROM happyview_records WHERE collection = $1 AND record::jsonb->'identifiers'->>'igdbId' = $2 " ..
    "LIMIT " .. CR_ROW_LIMIT,
    { CR_NSID.popfeed, igdb_id }
  ) or {}

  local out = {}
  for _, row in ipairs(rows) do
    local value = cr_normalise("popfeed", row.rating)
    if value then
      table.insert(out, { did = row.did, value = value, ts = row.ts })
    end
  end
  return out
end

--- Per-prompt averages from native rows, in prompt order. Every active prompt
-- is listed, rated or not, so a client can render the form from this alone.
local function cr_prompt_averages(native_rows)
  local by_prompt = {}
  for _, row in ipairs(native_rows) do
    by_prompt[row.prompt] = by_prompt[row.prompt] or {}
    table.insert(by_prompt[row.prompt], row)
  end

  local out = {}
  for _, prompt in ipairs(cr_active_prompts()) do
    local summary = cr_summarise(cr_latest_per_did(by_prompt[prompt.uri]))
    table.insert(out, {
      uri = prompt.uri,
      key = prompt.key,
      label = prompt.label,
      overall = prompt.overall == true,
      count = summary.count,
      average = cr_round(summary.average),
    })
  end
  return out
end

--- The whole community score for a game record (`game` as db.get returns it).
local function cr_community_score(game_uri, game)
  local igdb_id = cr_igdb_id(game)
  local native = cr_native_rows(game_uri)

  local overall = cr_overall_prompt()
  local native_overall = {}
  if overall then
    for _, row in ipairs(native) do
      if row.prompt == overall.uri then table.insert(native_overall, row) end
    end
  end

  local combined = cr_combine({
    cartridge = cr_latest_per_did(native_overall),
    postgame = cr_latest_per_did(cr_postgame_rows(game_uri, igdb_id)),
    popfeed = cr_latest_per_did(cr_popfeed_rows(igdb_id)),
  })

  combined.prompts = cr_prompt_averages(native)
  return combined
end

--- Tally is/not reviews into adjectives.
--
-- `reviews` are { did, tags, ts } with tags as in at.isnot.review. A person's
-- latest review wins per adjective; adjectives compare case-insensitively.
-- Direction 0 is "no comment" and isn't counted. Returns adjectives sorted by
-- how many people used them, then alphabetically, each with the number who
-- said it is and is not.
local function cr_tally_adjectives(reviews, limit)
  -- did -> adjective key -> { direction, ts, label }
  local per_did = {}
  for _, review in ipairs(reviews or {}) do
    if review.did and type(review.tags) == "table" then
      per_did[review.did] = per_did[review.did] or {}
      local mine = per_did[review.did]
      -- Within one record, a repeated adjective keeps its last entry.
      for _, tag in ipairs(review.tags) do
        local adjective = type(tag) == "table" and tag.adjective
        local direction = type(tag) == "table" and tonumber(tag.direction)
        if type(adjective) == "string" and direction then
          local label = adjective:match("^%s*(.-)%s*$")
          local key = label:lower()
          if key ~= "" then
            local current = mine[key]
            if not current or (review.ts or "") >= (current.ts or "") then
              mine[key] = { direction = direction, ts = review.ts, label = label }
            end
          end
        end
      end
    end
  end

  local tally = {}
  for _, adjectives in pairs(per_did) do
    for key, entry in pairs(adjectives) do
      if entry.direction ~= 0 then
        local t = tally[key] or { adjective = entry.label, is = 0, isNot = 0 }
        if entry.direction > 0 then t.is = t.is + 1 else t.isNot = t.isNot + 1 end
        tally[key] = t
      end
    end
  end

  local out = {}
  for _, t in pairs(tally) do table.insert(out, t) end
  table.sort(out, function(a, b)
    local na, nb = a.is + a.isNot, b.is + b.isNot
    if na ~= nb then return na > nb end
    return a.adjective:lower() < b.adjective:lower()
  end)

  local limited = {}
  for i = 1, math.min(#out, limit or #out) do
    local t = out[i]
    t.direction = (t.is >= t.isNot) and "is" or "isNot"
    table.insert(limited, t)
  end

  local people = 0
  for _ in pairs(per_did) do people = people + 1 end
  return { adjectives = limited, reviewers = people }
end

--- is/not reviews of one game as { did, uri, tags, ts, locale, record }.
local function cr_isnot_rows(game_uri, did)
  local sql = "SELECT uri, did, CAST(record AS TEXT) AS record FROM happyview_records " ..
    "WHERE collection = $1 AND record::jsonb->'subject'->>'uri' = $2"
  local binds = { CR_NSID.isnot, game_uri }
  if did then
    sql = sql .. " AND did = $3"
    table.insert(binds, did)
  end
  sql = sql .. " LIMIT " .. CR_ISNOT_ROW_LIMIT

  local out = {}
  for _, row in ipairs(db.raw(sql, binds) or {}) do
    local rec = cr_decode(row.record)
    if type(rec) == "table" and cr_subject_uri(rec.subject) == game_uri then
      table.insert(out, {
        uri = row.uri,
        did = row.did,
        tags = rec.tags,
        locale = rec.locale,
        ts = rec.updatedAt or rec.createdAt,
        record = rec,
      })
    end
  end
  return out
end

--- True when `uri` names a game record we index.
local function cr_is_game_uri(uri)
  if type(uri) ~= "string" then return false end
  if not uri:find("/" .. CR_NSID.game .. "/", 1, true) then return false end
  return db.get(uri) ~= nil
end
-- <<< generated from src/shared/community_ratings.lua

--- The caller's rate records for this game, grouped by prompt uri, oldest
--- first. More than one per prompt only happens if another client wrote one.
local function existing_rates(game_uri)
  local rows = db.raw(
    "SELECT uri, CAST(record AS TEXT) AS record FROM happyview_records " ..
    "WHERE collection = $1 AND did = $2 AND record::jsonb->'subject'->>'uri' = $3 " ..
    "ORDER BY record::jsonb->>'createdAt' ASC",
    { CR_NSID.rate, caller_did, game_uri }
  ) or {}

  local by_prompt = {}
  for _, row in ipairs(rows) do
    local rec = cr_decode(row.record)
    local prompt_uri = type(rec) == "table" and type(rec.prompt) == "table" and rec.prompt.uri
    if prompt_uri then
      by_prompt[prompt_uri] = by_prompt[prompt_uri] or {}
      table.insert(by_prompt[prompt_uri], row.uri)
    end
  end
  return by_prompt
end

--- The prompt record's current cid, for the strongRef.
local function prompt_cid(uri)
  local rows = db.raw("SELECT cid FROM happyview_records WHERE uri = $1 LIMIT 1", { uri }) or {}
  return rows[1] and rows[1].cid or nil
end

local function delete_all(uris)
  for _, uri in ipairs(uris or {}) do
    local record = Record.load(uri)
    if record then record:delete() end
  end
end

function handle()
  if not caller_did or caller_did == "" then
    error("unauthorized: sign in to rate games")
  end

  local subject = input.subject
  if not cr_is_game_uri(subject) then
    error("subject must be a game record")
  end

  if type(input.ratings) ~= "table" then
    error("ratings is required")
  end

  -- Validate everything before writing anything, so a bad entry can't leave
  -- half of a submission applied.
  local wanted = {}
  for _, item in ipairs(input.ratings) do
    local prompt = cr_prompt_by_uri(item.prompt)
    if not prompt then
      error("unknown prompt: " .. tostring(item.prompt))
    end
    if item.value ~= nil and not cr_valid_value(item.value) then
      error("value must be a whole number from " .. CR_SCALE.min .. " to " .. CR_SCALE.max)
    end
    wanted[prompt.uri] = { prompt = prompt, value = item.value }
  end

  local existing = existing_rates(subject)
  local out = {}

  for _, prompt in ipairs(cr_active_prompts()) do
    local change = wanted[prompt.uri]
    local uris = existing[prompt.uri] or {}

    if change and change.value == nil then
      delete_all(uris)
    elseif change then
      local cid = prompt_cid(prompt.uri)
      if not cid then
        error("prompt record is not indexed: " .. prompt.uri)
      end

      local fields = {
        subject = { ["$type"] = CR_SUBJECT_URI_TYPE, uri = subject },
        prompt = { uri = prompt.uri, cid = cid },
        value = { ["$type"] = CR_INTERVAL_VALUE_TYPE, value = change.value },
      }

      -- Change in place: the oldest record keeps its rkey and createdAt.
      local record = uris[1] and Record.load(uris[1]) or nil
      if record then
        record.subject = fields.subject
        record.prompt = fields.prompt
        record.value = fields.value
      else
        fields.createdAt = now()
        record = Record.new(CR_NSID.rate, fields)
      end
      record:save()

      local extra = {}
      for i = 2, #uris do table.insert(extra, uris[i]) end
      delete_all(extra)

      table.insert(out, { prompt = prompt.uri, value = change.value, uri = record._uri })
    end
  end

  return { ratings = toarray(out) }
end
