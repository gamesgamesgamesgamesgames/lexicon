-- >>> generated from src/shared/livestreams.lua — do not edit
-- Livestreams: Streamplace streams that are live right now and playing a
-- given game.
--
-- THIS FILE IS A SOURCE, NOT A HANDLER. `bun run generate:shared` inlines it
-- into every handler that marks a slot for it. Do not edit the copies.
--
-- Declarations only: no `return`, no `function handle()`. Reads the handler
-- globals `db`, `json` and `now`, and `atproto` when it has label lookups.
--
-- Everything here reads records HappyView has indexed. Nothing calls
-- Streamplace's own API.

-- Every NSID the feature reads, in one place.
local LS_NSID = {
  livestream = "place.stream.livestream",
  metadata = "place.stream.metadata.configuration",
}

-- The activity union member that names a game. Its `uri` is the at-uri of a
-- games.gamesgamesgamesgames.game record, because Streamplace's game picker
-- searches our catalogue.
local LS_ACTIVITY_GAME = "place.stream.defs#activityGame"

-- A stream is live while its station keeps rewriting `lastSeenAt`, which it
-- does about once a minute. A record that stops being rewritten without ever
-- getting `endedAt` (a crashed station) is stale, not live.
--
-- The record's own `idleTimeoutSeconds` sets the window. Streamplace's default
-- is 300. Zero there means "never time out", which would keep a crashed
-- stream live for ever, so zero, a missing value and anything longer than the
-- default all use the default: a stream leaves the page within five minutes
-- of its last heartbeat.
local LS_DEFAULT_IDLE_SECONDS = 300
local LS_MAX_IDLE_SECONDS = 300

-- `lastSeenAt` is client-declared. A heartbeat further in the future than this
-- would keep a stream live for as long as it is ahead, so it isn't trusted.
local LS_MAX_CLOCK_SKEW_SECONDS = 60

-- The SQL prefilter is a text comparison on `lastSeenAt`, so it has to be
-- loose enough for any UTC offset a client might write (up to 14 hours). The
-- exact check happens in Lua, on parsed times.
local LS_PREFILTER_SECONDS = 15 * 3600

-- Upper bound on candidate rows per game. Stale and ended records are mostly
-- cut by the query, so this only matters for a very popular game.
local LS_ROW_LIMIT = 200

-- Labels that hide a stream from a game page, whether a labeler put them on
-- the livestream record or on the streamer's account.
local LS_HIDDEN_LABELS = {
  ["!hide"] = true,
  ["!takedown"] = true,
  ["!warn"] = true,
  ["porn"] = true,
  ["sexual"] = true,
  ["nudity"] = true,
  ["graphic-media"] = true,
  ["gore"] = true,
}

--- Decode a value db.raw may hand back either as JSON text or as a table.
local function ls_decode(value)
  if type(value) == "string" then
    local ok, decoded = pcall(json.decode, value)
    if ok then return decoded end
    return nil
  end
  return value
end

--- Days since 1970-01-01 for a proleptic Gregorian date (Howard Hinnant's
-- days_from_civil). Pure arithmetic, so it doesn't depend on the host's
-- timezone the way os.time does.
local function ls_days_from_civil(y, m, d)
  if m <= 2 then y = y - 1 end
  local era = (y >= 0 and y or y - 399) // 400
  local yoe = y - era * 400
  local mp = (m + 9) % 12
  local doy = (153 * mp + 2) // 5 + d - 1
  local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
  return era * 146097 + doe - 719468
end

--- An RFC 3339 datetime as whole seconds since the epoch, or nil when it
-- isn't one. Fractional seconds are dropped; an offset is applied.
local function ls_epoch(value)
  if type(value) ~= "string" then return nil end
  local y, mo, d, h, mi, s, rest =
    value:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[Tt ](%d%d):(%d%d):(%d%d)(.*)$")
  if not y then return nil end
  y, mo, d, h, mi, s = tonumber(y), tonumber(mo), tonumber(d), tonumber(h), tonumber(mi), tonumber(s)
  if mo < 1 or mo > 12 or d < 1 or d > 31 or h > 23 or mi > 59 or s > 60 then
    return nil
  end

  rest = rest:gsub("^%.%d+", "")
  local offset
  if rest == "Z" or rest == "z" then
    offset = 0
  else
    local sign, oh, om = rest:match("^([+-])(%d%d):(%d%d)$")
    if not sign then return nil end
    offset = tonumber(oh) * 3600 + tonumber(om) * 60
    if sign == "-" then offset = -offset end
  end

  return ls_days_from_civil(y, mo, d) * 86400 + h * 3600 + mi * 60 + s - offset
end

--- Seconds since the epoch as an ISO 8601 UTC datetime.
local function ls_iso(epoch)
  local days = epoch // 86400
  local secs = epoch % 86400
  -- civil_from_days, the inverse of ls_days_from_civil.
  local z = days + 719468
  local era = (z >= 0 and z or z - 146096) // 146097
  local doe = z - era * 146097
  local yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
  local y = yoe + era * 400
  local doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
  local mp = (5 * doy + 2) // 153
  local d = doy - (153 * mp + 2) // 5 + 1
  local m = mp < 10 and mp + 3 or mp - 9
  if m <= 2 then y = y + 1 end
  return string.format("%04d-%02d-%02dT%02d:%02d:%02dZ",
    y, m, d, secs // 3600, (secs % 3600) // 60, secs % 60)
end

--- The idle window for one record, in seconds.
local function ls_idle_seconds(record)
  local idle = tonumber(record.idleTimeoutSeconds)
  if not idle or idle <= 0 or idle > LS_MAX_IDLE_SECONDS then
    return LS_DEFAULT_IDLE_SECONDS
  end
  return idle
end

--- The game at-uri a livestream record says it is playing, or nil when its
-- activity isn't a game.
local function ls_game_uri(record)
  local activity = type(record) == "table" and record.activity or nil
  if type(activity) ~= "table" then return nil end
  if activity["$type"] ~= LS_ACTIVITY_GAME then return nil end
  if type(activity.uri) ~= "string" then return nil end
  return activity.uri
end

--- True when a livestream record is live at `now_epoch` and playing `game_uri`.
--
-- Live means: the activity is this game, there is no `endedAt`, and the last
-- heartbeat is inside the record's idle window and not in the future.
local function ls_is_live(record, game_uri, now_epoch)
  if type(record) ~= "table" then return false end
  if ls_game_uri(record) ~= game_uri then return false end
  if record.endedAt ~= nil then return false end

  local seen = ls_epoch(record.lastSeenAt)
  if not seen then return false end
  if seen > now_epoch + LS_MAX_CLOCK_SKEW_SECONDS then return false end
  return now_epoch - seen <= ls_idle_seconds(record)
end

--- True when a streamer's metadata configuration carries a content warning.
--
-- Streamplace keeps warnings on one record per account
-- (place.stream.metadata.configuration, key `self`), not on each livestream,
-- so a warning applies to every stream that account runs. Any warning at all
-- hides the stream; a `warnings` value that isn't a list is treated as one.
local function ls_has_content_warning(config)
  if type(config) ~= "table" then return false end
  local cw = config.contentWarnings
  if cw == nil then return false end
  if type(cw) ~= "table" then return true end
  local warnings = cw.warnings
  if warnings == nil then return false end
  if type(warnings) ~= "table" then return true end
  return next(warnings) ~= nil
end

--- True when any label in `labels` hides a stream.
local function ls_has_hiding_label(labels)
  for _, label in ipairs(labels or {}) do
    if type(label) == "table" and LS_HIDDEN_LABELS[label.val] then return true end
  end
  return false
end

--- DIDs among `dids` whose metadata configuration has a content warning.
local function ls_warned_dids(dids)
  local warned = {}
  if #dids == 0 then return warned end

  local binds = { LS_NSID.metadata }
  local slots = {}
  for i, did in ipairs(dids) do
    table.insert(binds, did)
    table.insert(slots, "$" .. (i + 1))
  end

  local rows = db.raw(
    "SELECT did, CAST(record AS TEXT) AS record FROM happyview_records " ..
    "WHERE collection = $1 AND did IN (" .. table.concat(slots, ", ") .. ")",
    binds
  ) or {}

  for _, row in ipairs(rows) do
    if ls_has_content_warning(ls_decode(row.record)) then
      warned[row.did] = true
    end
  end
  return warned
end

--- Uris (of records or accounts) with a label that hides the stream. Empty
-- when this HappyView has no label lookup.
local function ls_labelled(uris)
  local hidden = {}
  if #uris == 0 then return hidden end
  if type(atproto) ~= "table" or type(atproto.get_labels_batch) ~= "function" then
    return hidden
  end
  local ok, by_uri = pcall(atproto.get_labels_batch, uris)
  if not ok or type(by_uri) ~= "table" then return hidden end
  for _, uri in ipairs(uris) do
    if ls_has_hiding_label(by_uri[uri]) then hidden[uri] = true end
  end
  return hidden
end

--- The thumbnail blob's CID, or nil.
local function ls_thumb_cid(record)
  local thumb = record.thumb
  if type(thumb) ~= "table" then return nil end
  local ref = thumb.ref
  if type(ref) == "table" and type(ref["$link"]) == "string" then return ref["$link"] end
  if type(ref) == "string" then return ref end
  -- Legacy blob shape.
  if type(thumb.cid) == "string" then return thumb.cid end
  return nil
end

--- A live stream as the query returns it.
local function ls_view(row, record)
  local view = {
    uri = row.uri,
    did = row.did,
    title = type(record.title) == "string" and record.title or "",
    startedAt = record.createdAt,
    lastSeenAt = record.lastSeenAt,
  }
  -- canonicalUrl is where the stream is meant to be watched; url is a hint
  -- for other Streamplace nodes that usually points there too. Only https
  -- links are passed on, since clients render them as links.
  for _, field in ipairs({ "canonicalUrl", "url" }) do
    local candidate = record[field]
    if type(candidate) == "string" and candidate:match("^https://[^%s]+$") then
      view.url = candidate
      break
    end
  end
  view.thumb = ls_thumb_cid(record)
  return view
end

--- Live streams playing `game_uri`, most recently started first, one per
-- streamer, without streams that carry a content warning or a hiding label.
-- `now_iso` is the current time as now() returns it.
local function ls_live_streams(game_uri, now_iso, limit)
  local now_epoch = ls_epoch(now_iso)
  if not now_epoch then return {} end

  local rows = db.raw(
    "SELECT uri, did, CAST(record AS TEXT) AS record FROM happyview_records " ..
    "WHERE collection = $1 " ..
    "AND record::jsonb->'activity'->>'uri' = $2 " ..
    "AND record::jsonb->'activity'->>'$type' = $3 " ..
    "AND record::jsonb->>'endedAt' IS NULL " ..
    "AND record::jsonb->>'lastSeenAt' >= $4 " ..
    "LIMIT " .. LS_ROW_LIMIT,
    { LS_NSID.livestream, game_uri, LS_ACTIVITY_GAME, ls_iso(now_epoch - LS_PREFILTER_SECONDS) }
  ) or {}

  -- One stream per streamer: the freshest heartbeat wins.
  local best = {}
  for _, row in ipairs(rows) do
    local record = ls_decode(row.record)
    if row.did and ls_is_live(record, game_uri, now_epoch) then
      local seen = ls_epoch(record.lastSeenAt)
      local current = best[row.did]
      if not current or seen > current.seen then
        best[row.did] = { row = row, record = record, seen = seen }
      end
    end
  end

  local dids, uris = {}, {}
  for did, entry in pairs(best) do
    table.insert(dids, did)
    table.insert(uris, did)
    table.insert(uris, entry.row.uri)
  end
  table.sort(dids)

  local warned = ls_warned_dids(dids)
  local labelled = ls_labelled(uris)

  local live = {}
  for _, did in ipairs(dids) do
    local entry = best[did]
    if not warned[did] and not labelled[did] and not labelled[entry.row.uri] then
      table.insert(live, entry)
    end
  end

  -- Ordered by start time rather than heartbeat, which every station
  -- rewrites each minute and would reshuffle the list on every refresh.
  table.sort(live, function(a, b)
    local sa = ls_epoch(a.record.createdAt) or 0
    local sb = ls_epoch(b.record.createdAt) or 0
    if sa ~= sb then return sa > sb end
    return a.row.uri < b.row.uri
  end)

  local out = {}
  for i = 1, math.min(#live, limit or #live) do
    table.insert(out, ls_view(live[i].row, live[i].record))
  end
  return out
end
-- <<< generated from src/shared/livestreams.lua

local DEFAULT_LIMIT = 10
local MAX_LIMIT = 50

function handle()
  local game = params.game
  -- No game, no streams. Answer the empty shape rather than querying with a
  -- nil bind, which db.raw drops and turns into a 500.
  if type(game) ~= "string" or game == "" then
    return { streams = toarray({}) }
  end

  local limit = math.floor(tonumber(params.limit) or DEFAULT_LIMIT)
  if limit < 1 then limit = 1 end
  if limit > MAX_LIMIT then limit = MAX_LIMIT end

  return { streams = toarray(ls_live_streams(game, now(), limit)) }
end
