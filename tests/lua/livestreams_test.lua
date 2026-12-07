package.path = "scripts/lua/?.lua;" .. package.path
local t = require("harness")

local SHARED = "src/shared/livestreams.lua"
local HANDLER = "src/scripts/games/gamesgamesgamesgames/getLiveStreams.lua"

local GAME_URI = "at://did:web:games.example/games.gamesgamesgamesgames.game/3game"
local OTHER_GAME_URI = "at://did:web:games.example/games.gamesgamesgamesgames.game/3other"
local LIVESTREAM = "place.stream.livestream"
local METADATA = "place.stream.metadata.configuration"
local ACTIVITY_GAME = "place.stream.defs#activityGame"
local ACTIVITY_LABEL = "place.stream.defs#activityLabel"

local NOW = "2026-12-07T12:00:00Z"

local function shared(env)
  return t.load_shared(SHARED, {
    "ls_epoch", "ls_iso", "ls_is_live", "ls_idle_seconds", "ls_has_content_warning",
    "ls_game_uri", "ls_thumb_cid",
  }, env or { json = {}, db = {} })
end

local function stream(fields)
  local record = {
    ["$type"] = LIVESTREAM,
    title = "Speedrun practice",
    url = "https://stream.example/streamer",
    createdAt = "2026-12-07T11:00:00Z",
    lastSeenAt = "2026-12-07T11:59:30Z",
    idleTimeoutSeconds = 300,
    activity = { ["$type"] = ACTIVITY_GAME, uri = GAME_URI, name = "Example" },
    thumb = { ["$type"] = "blob", ref = { ["$link"] = "bafkthumb" }, mimeType = "image/jpeg", size = 100 },
  }
  for k, v in pairs(fields or {}) do
    if v == "nil" then record[k] = nil else record[k] = v end
  end
  return record
end

-- ---------------------------------------------------------------------------
-- Time
-- ---------------------------------------------------------------------------

t.test("datetimes parse to epoch seconds, offsets and fractions included", function()
  local s = shared()
  t.eq(s.ls_epoch("1970-01-01T00:00:00Z"), 0, "epoch")
  t.eq(s.ls_epoch("2026-12-07T12:00:00Z"), 1796644800, "a known instant")
  t.eq(s.ls_epoch("2026-12-07T12:00:00.798Z"), 1796644800, "fraction dropped")
  t.eq(s.ls_epoch("2026-12-07T06:00:00-06:00"), 1796644800, "negative offset")
  t.eq(s.ls_epoch("2026-12-07T13:00:00+01:00"), 1796644800, "positive offset")
  t.eq(s.ls_epoch("2024-02-29T00:00:00Z"), 1709164800, "leap day")
end)

t.test("anything that isn't an RFC 3339 datetime has no time", function()
  local s = shared()
  t.eq(s.ls_epoch(nil), nil, "missing")
  t.eq(s.ls_epoch(1796644800), nil, "a number")
  t.eq(s.ls_epoch("yesterday"), nil, "words")
  t.eq(s.ls_epoch("2026-12-07"), nil, "date only")
  t.eq(s.ls_epoch("2026-12-07T12:00:00"), nil, "no offset")
  t.eq(s.ls_epoch("2026-13-07T12:00:00Z"), nil, "month 13")
end)

t.test("epoch seconds format back to the same UTC datetime", function()
  local s = shared()
  t.eq(s.ls_iso(0), "1970-01-01T00:00:00Z", "epoch")
  t.eq(s.ls_iso(1796644800), NOW, "round trip")
  t.eq(s.ls_iso(1709164800), "2024-02-29T00:00:00Z", "leap day")
  t.eq(s.ls_iso(1796644800 - 15 * 3600), "2026-12-06T21:00:00Z", "the prefilter cutoff")
end)

-- ---------------------------------------------------------------------------
-- The live filter
-- ---------------------------------------------------------------------------

t.test("a fresh stream with no endedAt playing the game is live", function()
  local s = shared()
  local now = s.ls_epoch(NOW)
  t.truthy(s.ls_is_live(stream(), GAME_URI, now), "fresh")
  t.truthy(s.ls_is_live(stream({ lastSeenAt = "2026-12-07T11:55:00Z" }), GAME_URI, now), "exactly 300s old")
end)

t.test("an ended stream is not live, however fresh its heartbeat", function()
  local s = shared()
  local now = s.ls_epoch(NOW)
  t.falsy(s.ls_is_live(stream({ endedAt = "2026-12-07T11:59:40Z" }), GAME_URI, now), "ended")
end)

t.test("a stale stream is not live", function()
  local s = shared()
  local now = s.ls_epoch(NOW)
  t.falsy(s.ls_is_live(stream({ lastSeenAt = "2026-12-07T11:54:59Z" }), GAME_URI, now), "301s old")
  t.falsy(s.ls_is_live(stream({ lastSeenAt = "2026-11-01T00:00:00Z" }), GAME_URI, now), "weeks old")
  t.falsy(s.ls_is_live(stream({ lastSeenAt = "nil" }), GAME_URI, now), "never seen")
  t.falsy(s.ls_is_live(stream({ lastSeenAt = "soon" }), GAME_URI, now), "unparseable")
end)

t.test("the record's idle timeout narrows the window but never widens it", function()
  local s = shared()
  local now = s.ls_epoch(NOW)
  local ninety_old = "2026-12-07T11:58:30Z"
  t.falsy(s.ls_is_live(stream({ idleTimeoutSeconds = 60, lastSeenAt = ninety_old }), GAME_URI, now), "60s timeout")
  t.truthy(s.ls_is_live(stream({ idleTimeoutSeconds = 120, lastSeenAt = ninety_old }), GAME_URI, now), "120s timeout")

  local ten_min_old = "2026-12-07T11:50:00Z"
  t.falsy(s.ls_is_live(stream({ idleTimeoutSeconds = 3600, lastSeenAt = ten_min_old }), GAME_URI, now), "an hour is capped")
  t.falsy(s.ls_is_live(stream({ idleTimeoutSeconds = 0, lastSeenAt = ten_min_old }), GAME_URI, now), "zero is not forever")
  t.falsy(s.ls_is_live(stream({ idleTimeoutSeconds = "nil", lastSeenAt = ten_min_old }), GAME_URI, now), "missing uses 300")
  t.eq(s.ls_idle_seconds({ idleTimeoutSeconds = -5 }), 300, "negative")
end)

t.test("a heartbeat from the future is not trusted", function()
  local s = shared()
  local now = s.ls_epoch(NOW)
  t.truthy(s.ls_is_live(stream({ lastSeenAt = "2026-12-07T12:00:30Z" }), GAME_URI, now), "30s ahead: clock skew")
  t.falsy(s.ls_is_live(stream({ lastSeenAt = "2027-01-01T00:00:00Z" }), GAME_URI, now), "weeks ahead")
end)

t.test("a stream playing a different game is not live for this one", function()
  local s = shared()
  local now = s.ls_epoch(NOW)
  local other = stream({ activity = { ["$type"] = ACTIVITY_GAME, uri = OTHER_GAME_URI } })
  t.falsy(s.ls_is_live(other, GAME_URI, now), "other game")
  t.truthy(s.ls_is_live(other, OTHER_GAME_URI, now), "but live for its own")
end)

t.test("a label activity, or none, never matches a game", function()
  local s = shared()
  local now = s.ls_epoch(NOW)
  -- A label activity carrying a uri anyway must not match on it.
  local label = stream({ activity = { ["$type"] = ACTIVITY_LABEL, label = "just_chatting", uri = GAME_URI } })
  t.falsy(s.ls_is_live(label, GAME_URI, now), "label activity")
  t.falsy(s.ls_is_live(stream({ activity = "nil" }), GAME_URI, now), "no activity")
  t.falsy(s.ls_is_live(stream({ activity = { uri = GAME_URI } }), GAME_URI, now), "untyped activity")
  t.eq(s.ls_game_uri(label), nil, "no game uri from a label")
end)

-- ---------------------------------------------------------------------------
-- Content warnings and thumbnails
-- ---------------------------------------------------------------------------

t.test("any Streamplace content warning counts", function()
  local s = shared()
  t.falsy(s.ls_has_content_warning(nil), "no configuration")
  t.falsy(s.ls_has_content_warning({}), "no warnings object")
  t.falsy(s.ls_has_content_warning({ contentWarnings = {} }), "no warnings list")
  t.falsy(s.ls_has_content_warning({ contentWarnings = { warnings = {} } }), "empty list")
  t.truthy(s.ls_has_content_warning({ contentWarnings = { warnings = {
    "place.stream.metadata.contentWarnings#fantasyViolence",
  } } }), "one warning")
  t.truthy(s.ls_has_content_warning({ contentWarnings = { warnings = "nudity" } }), "malformed list")
  t.truthy(s.ls_has_content_warning({ contentWarnings = "yes" }), "malformed object")
end)

t.test("the thumbnail is the blob's CID", function()
  local s = shared()
  t.eq(s.ls_thumb_cid(stream()), "bafkthumb", "blob ref")
  t.eq(s.ls_thumb_cid(stream({ thumb = "nil" })), nil, "none")
  t.eq(s.ls_thumb_cid(stream({ thumb = { cid = "bafklegacy", mimeType = "image/jpeg" } })), "bafklegacy", "legacy blob")
end)

-- ---------------------------------------------------------------------------
-- The handler, against a fake database
-- ---------------------------------------------------------------------------

-- Models each query's WHERE clause, so a test can put an ended, stale or
-- other-game record in the table and see the handler exclude it. A stub that
-- returned every row would pass with the filters deleted.
local function fake_db(state)
  local db = {}

  function db.raw(sql, bind)
    table.insert(state.calls, { sql = sql, bind = bind })
    local out = {}

    if bind[1] == LIVESTREAM then
      t.truthy(sql:find("activity'->>'uri' = $2", 1, true), "matches the activity uri")
      t.truthy(sql:find("endedAt' IS NULL", 1, true), "drops ended streams")
      t.truthy(sql:find("lastSeenAt' >= $4", 1, true), "prefilters on lastSeenAt")
      for _, row in ipairs(state.records) do
        local rec = row.record
        local activity = type(rec.activity) == "table" and rec.activity or {}
        if row.collection == LIVESTREAM
          and activity.uri == bind[2]
          and activity["$type"] == bind[3]
          and rec.endedAt == nil
          and type(rec.lastSeenAt) == "string" and rec.lastSeenAt >= bind[4] then
          table.insert(out, { uri = row.uri, did = row.did, record = rec })
        end
      end
    elseif bind[1] == METADATA then
      local wanted = {}
      for i = 2, #bind do wanted[bind[i]] = true end
      for _, row in ipairs(state.records) do
        if row.collection == METADATA and wanted[row.did] then
          table.insert(out, { did = row.did, record = row.record })
        end
      end
    else
      error("unexpected query: " .. sql)
    end
    return out
  end

  return db
end

local function new_state()
  return { records = {}, calls = {}, labels = {}, next_rkey = 0 }
end

local function add(state, collection, did, record, rkey)
  state.next_rkey = state.next_rkey + 1
  local uri = "at://" .. did .. "/" .. collection .. "/" .. (rkey or ("r" .. state.next_rkey))
  table.insert(state.records, { uri = uri, did = did, collection = collection, record = record })
  return uri
end

local function run(state, options)
  options = options or {}
  local sandbox = {
    params = options.params or { game = GAME_URI },
    db = fake_db(state),
    json = { decode = function(value) return value end },
    toarray = function(value) return value end,
    now = function() return options.now or NOW end,
    atproto = options.atproto,
  }
  setmetatable(sandbox, { __index = _G })
  local chunk = assert(loadfile(HANDLER, "t", sandbox))
  chunk()
  return sandbox.handle()
end

local function uris(result)
  local out = {}
  for _, s in ipairs(result.streams) do table.insert(out, s.uri) end
  return out
end

t.test("getLiveStreams returns only fresh, unended streams of this game", function()
  local state = new_state()
  local live = add(state, LIVESTREAM, "did:plc:live", stream())
  add(state, LIVESTREAM, "did:plc:ended", stream({ endedAt = "2026-12-07T11:59:00Z" }))
  add(state, LIVESTREAM, "did:plc:stale", stream({ lastSeenAt = "2026-12-07T11:40:00Z" }))
  add(state, LIVESTREAM, "did:plc:ancient", stream({ lastSeenAt = "2026-10-01T00:00:00Z" }))
  add(state, LIVESTREAM, "did:plc:other", stream({ activity = { ["$type"] = ACTIVITY_GAME, uri = OTHER_GAME_URI } }))
  add(state, LIVESTREAM, "did:plc:label", stream({ activity = { ["$type"] = ACTIVITY_LABEL, label = "music" } }))

  local result = run(state)
  t.deep_eq(uris(result), { live }, "only the live stream")

  local s = result.streams[1]
  t.eq(s.did, "did:plc:live", "did")
  t.eq(s.title, "Speedrun practice", "title")
  t.eq(s.url, "https://stream.example/streamer", "url")
  t.eq(s.thumb, "bafkthumb", "thumb cid")
  t.eq(s.startedAt, "2026-12-07T11:00:00Z", "startedAt")

  local call = state.calls[1]
  t.eq(call.bind[2], GAME_URI, "bound the game uri")
  t.eq(call.bind[3], ACTIVITY_GAME, "bound the game activity type")
  t.eq(call.bind[4], "2026-12-06T21:00:00Z", "a loose text cutoff; the exact one is in Lua")
end)

t.test("getLiveStreams leaves out streams whose account sets a content warning", function()
  local state = new_state()
  local clean = add(state, LIVESTREAM, "did:plc:clean", stream())
  add(state, LIVESTREAM, "did:plc:warned", stream())
  add(state, METADATA, "did:plc:warned", { contentWarnings = { warnings = {
    "place.stream.metadata.contentWarnings#language",
  } } }, "self")
  add(state, METADATA, "did:plc:clean", { contentWarnings = { warnings = {} } }, "self")

  t.deep_eq(uris(run(state)), { clean }, "warned stream excluded")
end)

t.test("getLiveStreams leaves out streams a labeler hid, on the record or the account", function()
  local state = new_state()
  local clean = add(state, LIVESTREAM, "did:plc:clean", stream())
  local labelled = add(state, LIVESTREAM, "did:plc:rec", stream())
  add(state, LIVESTREAM, "did:plc:acct", stream())

  local asked
  local atproto = {
    get_labels_batch = function(list)
      asked = list
      local out = {}
      for _, uri in ipairs(list) do out[uri] = {} end
      out[labelled] = { { val = "porn", src = "did:plc:labeler", uri = labelled } }
      out["did:plc:acct"] = { { val = "!hide", src = "did:plc:labeler", uri = "did:plc:acct" } }
      out["did:plc:clean"] = { { val = "harmless", src = "did:plc:labeler", uri = "did:plc:clean" } }
      return out
    end,
  }
  t.deep_eq(uris(run(state, { atproto = atproto })), { clean }, "both labelled streams excluded")
  t.eq(#asked, 6, "asked about each record and each account")

  local failing = { get_labels_batch = function() error("labeler down") end }
  t.eq(#run(state, { atproto = failing }).streams, 3, "a failed label lookup hides nothing")
end)

t.test("getLiveStreams lists each streamer once, newest stream first", function()
  local state = new_state()
  add(state, LIVESTREAM, "did:plc:a", stream({ createdAt = "2026-12-07T10:00:00Z", lastSeenAt = "2026-12-07T11:57:00Z" }))
  local a_fresh = add(state, LIVESTREAM, "did:plc:a", stream({ createdAt = "2026-12-07T09:00:00Z", lastSeenAt = "2026-12-07T11:59:50Z" }))
  local b = add(state, LIVESTREAM, "did:plc:b", stream({ createdAt = "2026-12-07T11:30:00Z" }))

  t.deep_eq(uris(run(state)), { b, a_fresh }, "one per streamer, by start time")
end)

t.test("getLiveStreams respects the limit", function()
  local state = new_state()
  for i = 1, 5 do
    add(state, LIVESTREAM, "did:plc:s" .. i, stream({ createdAt = string.format("2026-12-07T11:0%d:00Z", i) }))
  end
  t.eq(#run(state, { params = { game = GAME_URI, limit = 2 } }).streams, 2, "limit 2")
  t.eq(#run(state, { params = { game = GAME_URI, limit = 0 } }).streams, 1, "at least one")
end)

t.test("getLiveStreams links canonicalUrl first, then url, and only over https", function()
  local state = new_state()
  add(state, LIVESTREAM, "did:plc:a", stream({ url = "javascript:alert(1)" }))
  t.eq(run(state).streams[1].url, nil, "no url")

  state = new_state()
  add(state, LIVESTREAM, "did:plc:a", stream({ canonicalUrl = "https://watch.example/a" }))
  t.eq(run(state).streams[1].url, "https://watch.example/a", "canonicalUrl wins")

  state = new_state()
  add(state, LIVESTREAM, "did:plc:a", stream({ canonicalUrl = "http://watch.example/a" }))
  t.eq(run(state).streams[1].url, "https://stream.example/streamer", "falls back to url")
end)

t.test("getLiveStreams without a game answers empty without querying", function()
  local state = new_state()
  local result = run(state, { params = {} })
  t.eq(#result.streams, 0, "empty")
  t.eq(#state.calls, 0, "no query")
end)

t.report()
