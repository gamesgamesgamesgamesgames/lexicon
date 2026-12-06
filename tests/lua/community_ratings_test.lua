package.path = "scripts/lua/?.lua;" .. package.path
local t = require("harness")

local SHARED = "src/shared/community_ratings.lua"
local DIR = "src/scripts/games/gamesgamesgamesgames/community/"

local GAME_URI = "at://did:plc:pentaract/games.gamesgamesgamesgames.game/3abc"
local OTHER_GAME_URI = "at://did:plc:pentaract/games.gamesgamesgamesgames.game/3xyz"
local PROMPT = {
  overall = "at://did:plc:cartridge/community.lexicon.rating.prompt/3overall",
  gameplay = "at://did:plc:cartridge/community.lexicon.rating.prompt/3gameplay",
  story = "at://did:plc:cartridge/community.lexicon.rating.prompt/3story",
}
local PROMPT_ENV = "overall=" .. PROMPT.overall .. ", gameplay=" .. PROMPT.gameplay ..
  ",story=" .. PROMPT.story
local RATE_NSID = "community.lexicon.rating.rate"
local INTERVAL = "community.lexicon.rating.scale#intervalValue"

local function shared(env)
  return t.load_shared(SHARED, {
    "CR_NSID", "cr_normalise", "cr_igdb_id", "cr_latest_per_did", "cr_combine",
    "cr_tally_adjectives", "cr_active_prompts",
  }, { env = env or { CARTRIDGE_RATING_PROMPTS = PROMPT_ENV }, json = {}, db = {} })
end

-- ---------------------------------------------------------------------------
-- Normalisation
-- ---------------------------------------------------------------------------

t.test("every source is already on the 1-10 half-star scale", function()
  local s = shared()
  t.eq(s.cr_normalise("cartridge", 1), 1, "half a star")
  t.eq(s.cr_normalise("postgame", 7), 7, "3.5 stars")
  t.eq(s.cr_normalise("popfeed", 10), 10, "five stars")
  t.eq(s.cr_normalise("postgame", "8"), 8, "text from a jsonb ->> read")
end)

t.test("Popfeed's 0 means no stars, not a score", function()
  local s = shared()
  t.eq(s.cr_normalise("popfeed", 0), nil, "popfeed 0")
  t.eq(s.cr_normalise("popfeed", "0"), nil, "popfeed '0'")
end)

t.test("values off the scale are dropped, not clamped", function()
  local s = shared()
  t.eq(s.cr_normalise("postgame", 0), nil, "below")
  t.eq(s.cr_normalise("postgame", 11), nil, "above")
  t.eq(s.cr_normalise("cartridge", 6.5), nil, "fractional")
  t.eq(s.cr_normalise("postgame", "great"), nil, "not a number")
  t.eq(s.cr_normalise("postgame", nil), nil, "missing")
end)

-- ---------------------------------------------------------------------------
-- IGDB ids
-- ---------------------------------------------------------------------------

t.test("the IGDB id matches as canonical text whatever its stored type", function()
  local s = shared()
  t.eq(s.cr_igdb_id({ externalIds = { igdb = "1942" } }), "1942", "string")
  t.eq(s.cr_igdb_id({ externalIds = { igdb = 1942 } }), "1942", "integer")
  t.eq(s.cr_igdb_id({ externalIds = { igdb = " 1942 " } }), "1942", "padded")
  t.eq(s.cr_igdb_id({ externalIds = { igdb = "01942" } }), "1942", "leading zero")
end)

t.test("a game without a usable IGDB id has none", function()
  local s = shared()
  t.eq(s.cr_igdb_id({ externalIds = {} }), nil, "absent")
  t.eq(s.cr_igdb_id({}), nil, "no externalIds")
  t.eq(s.cr_igdb_id(nil), nil, "no game")
  t.eq(s.cr_igdb_id({ externalIds = { igdb = "" } }), nil, "empty")
  t.eq(s.cr_igdb_id({ externalIds = { igdb = "tt1234" } }), nil, "not numeric")
  t.eq(s.cr_igdb_id({ externalIds = { igdb = "0" } }), nil, "zero")
end)

-- ---------------------------------------------------------------------------
-- Prompts
-- ---------------------------------------------------------------------------

t.test("prompt uris come from the environment, in display order", function()
  local s = shared()
  local prompts = s.cr_active_prompts()
  t.eq(#prompts, 3, "only configured prompts")
  t.eq(prompts[1].key, "overall", "first")
  t.eq(prompts[1].uri, PROMPT.overall, "overall uri")
  t.truthy(prompts[1].overall, "overall flag")
  t.eq(prompts[2].key, "gameplay", "second, despite the spacing")
  t.eq(prompts[3].key, "story", "third")
end)

t.test("without the variable no prompt is offered", function()
  local s = shared({})
  t.eq(#s.cr_active_prompts(), 0, "none")
end)

t.test("a malformed entry is skipped, not guessed at", function()
  local s = shared({ CARTRIDGE_RATING_PROMPTS = "overall=https://example.com,story=" .. PROMPT.story })
  local prompts = s.cr_active_prompts()
  t.eq(#prompts, 1, "only the at-uri")
  t.eq(prompts[1].key, "story", "story kept")
end)

-- ---------------------------------------------------------------------------
-- Aggregation
-- ---------------------------------------------------------------------------

t.test("each person's latest rating wins", function()
  local s = shared()
  local best = s.cr_latest_per_did({
    { did = "did:a", value = 4, ts = "2026-01-01T00:00:00Z" },
    { did = "did:a", value = 9, ts = "2026-03-01T00:00:00Z" },
    { did = "did:a", value = 2, ts = "2026-02-01T00:00:00Z" },
    { did = "did:b", value = 6, ts = "2026-01-01T00:00:00Z" },
  })
  t.eq(best["did:a"].value, 9, "latest")
  t.eq(best["did:b"].value, 6, "only")
end)

t.test("the combined score counts a person once, preferring Cartridge", function()
  local s = shared()
  local result = s.cr_combine({
    cartridge = { ["did:a"] = { value = 10 } },
    postgame = { ["did:a"] = { value = 2 }, ["did:b"] = { value = 6 } },
    popfeed = { ["did:b"] = { value = 1 }, ["did:c"] = { value = 8 } },
  })

  t.eq(result.score.count, 3, "three people")
  -- did:a from Cartridge (10), did:b from Postgame (6), did:c from Popfeed (8).
  t.eq(result.score.average, "8.0", "combined average")

  t.eq(result.sources[1].source, "cartridge", "source order")
  t.eq(result.sources[2].count, 2, "postgame keeps its own count")
  t.eq(result.sources[2].average, "4.0", "postgame's own average")
  t.eq(result.sources[3].average, "4.5", "popfeed's own average")
end)

t.test("no ratings at all is a zero count with no average", function()
  local s = shared()
  local result = s.cr_combine({})
  t.eq(result.score.count, 0, "count")
  t.eq(result.score.average, nil, "average")
  t.eq(#result.sources, 3, "every source listed")
  t.eq(result.sources[1].count, 0, "zero")
end)

t.test("averages round to one decimal", function()
  local s = shared()
  local result = s.cr_combine({
    postgame = { ["did:a"] = { value = 7 }, ["did:b"] = { value = 8 }, ["did:c"] = { value = 8 } },
  })
  t.eq(result.score.average, "7.7", "7.666 rounds to 7.7")
end)

-- ---------------------------------------------------------------------------
-- is/not
-- ---------------------------------------------------------------------------

t.test("adjectives are tallied per person, case-insensitively", function()
  local s = shared()
  local tally = s.cr_tally_adjectives({
    { did = "did:a", ts = "2026-01-01T00:00:00Z", tags = {
      { adjective = "Cozy", direction = 1 }, { adjective = "short", direction = -1 },
    } },
    { did = "did:b", ts = "2026-01-01T00:00:00Z", tags = {
      { adjective = "cozy", direction = 2 }, { adjective = "short", direction = 1 },
      { adjective = "hard", direction = 0 },
    } },
    { did = "did:c", ts = "2026-01-01T00:00:00Z", tags = {
      { adjective = "short", direction = -2 },
    } },
  }, 10)

  t.eq(tally.reviewers, 3, "reviewers")
  t.eq(#tally.adjectives, 2, "'no comment' isn't counted")
  t.eq(tally.adjectives[1].adjective, "short", "most used first")
  t.eq(tally.adjectives[1].is, 1, "short: is")
  t.eq(tally.adjectives[1].isNot, 2, "short: is not")
  t.eq(tally.adjectives[1].direction, "isNot", "short leans not")
  t.eq(tally.adjectives[2].is, 2, "cozy: both said is")
  t.eq(tally.adjectives[2].direction, "is", "cozy leans is")
end)

t.test("a person's latest review decides their direction", function()
  local s = shared()
  local tally = s.cr_tally_adjectives({
    { did = "did:a", ts = "2026-02-01T00:00:00Z", tags = { { adjective = "long", direction = -1 } } },
    { did = "did:a", ts = "2026-01-01T00:00:00Z", tags = { { adjective = "long", direction = 1 } } },
  }, 10)
  t.eq(tally.adjectives[1].is, 0, "older review ignored")
  t.eq(tally.adjectives[1].isNot, 1, "newer review counted")
end)

t.test("the strip is limited", function()
  local s = shared()
  local tags = {}
  for i = 1, 20 do table.insert(tags, { adjective = "adj" .. string.format("%02d", i), direction = 1 }) end
  local tally = s.cr_tally_adjectives({ { did = "did:a", tags = tags } }, 5)
  t.eq(#tally.adjectives, 5, "limit")
  t.eq(tally.adjectives[1].adjective, "adj01", "ties sort alphabetically")
end)

-- ---------------------------------------------------------------------------
-- Handlers, against a fake database
-- ---------------------------------------------------------------------------

-- Models each query's filter, so a test can put a record for the wrong game
-- (or with the wrong IGDB id) in the table and see it excluded. A stub that
-- returned every row would pass with the WHERE clauses deleted.
local function fake_db(state)
  local db = {}

  function db.get(uri)
    return state.games[uri]
  end

  function db.raw(sql, bind)
    table.insert(state.calls, { sql = sql, bind = bind })
    local out = {}

    if sql:find("SELECT cid FROM", 1, true) then
      local cid = state.cids[bind[1]]
      return cid and { { cid = cid } } or {}
    end

    local collection = bind[1]
    local collections = { [bind[1]] = true }
    local in_list = sql:find("collection IN ($1, $2)", 1, true) ~= nil
    if in_list then collections[bind[2]] = true end
    for _, row in ipairs(state.records) do
      if collections[row.collection] then
        local rec = row.record
        local keep = false
        if collection == "at.postgame.game" then
          local game = rec.game or {}
          local at_uri = game.identifiers and game.identifiers.atUri
          keep = rec.rating ~= nil and (at_uri == bind[2]
            or (bind[3] ~= nil and game.igdbId ~= nil and tostring(game.igdbId) == bind[3]))
          if keep then
            table.insert(out, {
              did = row.did,
              rating = tostring(rec.rating),
              ts = rec.updatedAt or rec.createdAt,
            })
          end
        elseif collection == "social.popfeed.feed.review" then
          if rec.identifiers and rec.identifiers.igdbId == bind[2] then
            table.insert(out, { did = row.did, rating = tostring(rec.rating), ts = rec.createdAt })
          end
        else
          keep = type(rec.subject) == "table" and rec.subject.uri ~= nil
          if in_list then
            keep = keep and rec.subject.uri == bind[3]
          elseif sql:find("did = $2", 1, true) then
            keep = keep and row.did == bind[2] and rec.subject.uri == bind[3]
          elseif sql:find("did = $3", 1, true) then
            keep = keep and rec.subject.uri == bind[2] and row.did == bind[3]
          else
            keep = keep and rec.subject.uri == bind[2]
          end
          if keep then
            table.insert(out, { uri = row.uri, did = row.did, record = rec })
          end
        end
      end
    end
    return out
  end

  return db
end

local function new_state()
  return {
    games = {
      [GAME_URI] = { uri = GAME_URI, name = "Example", externalIds = { igdb = "1942" } },
      [OTHER_GAME_URI] = { uri = OTHER_GAME_URI, name = "Other", externalIds = { igdb = "7" } },
    },
    cids = {
      [PROMPT.overall] = "bafyoverall",
      [PROMPT.gameplay] = "bafygameplay",
      [PROMPT.story] = "bafystory",
      [GAME_URI] = "bafygame",
    },
    records = {},
    calls = {},
    saved = {},
    deleted = {},
    next_rkey = 1,
  }
end

local function add(state, collection, did, record, uri)
  state.next_rkey = state.next_rkey + 1
  uri = uri or ("at://" .. did .. "/" .. collection .. "/r" .. state.next_rkey)
  table.insert(state.records, { uri = uri, did = did, collection = collection, record = record })
  return uri
end

-- A Record API that writes through to `state.records`, so a write followed by a
-- read sees its own result.
local function fake_record(state, caller)
  local Record = {}
  Record.__index = Record

  local function find(uri)
    for i, row in ipairs(state.records) do
      if row.uri == uri then return i, row end
    end
  end

  function Record.new(collection, fields)
    local self = setmetatable({ _collection = collection }, Record)
    for k, v in pairs(fields) do self[k] = v end
    return self
  end

  function Record.load(uri)
    local _, row = find(uri)
    if not row then return nil end
    local self = setmetatable({ _collection = row.collection, _uri = uri }, Record)
    for k, v in pairs(row.record) do self[k] = v end
    return self
  end

  function Record:save()
    local fields = {}
    for k, v in pairs(self) do
      if type(k) == "string" and k:sub(1, 1) ~= "_" then fields[k] = v end
    end
    if self._uri then
      local _, row = find(self._uri)
      row.record = fields
    else
      self._uri = add(state, self._collection, caller, fields)
    end
    self._cid = "bafysaved"
    table.insert(state.saved, self._uri)
  end

  function Record:delete()
    local i = find(self._uri)
    if i then table.remove(state.records, i) end
    table.insert(state.deleted, self._uri)
  end

  return Record
end

local function run(name, state, options)
  options = options or {}
  local sandbox = {
    params = options.params or {},
    input = options.input or {},
    caller_did = options.caller_did,
    env = options.env or { CARTRIDGE_RATING_PROMPTS = PROMPT_ENV },
    db = fake_db(state),
    json = { decode = function(value) return value end },
    toarray = function(value) return value end,
    now = function() return options.now or "2026-12-06T12:00:00Z" end,
    Record = fake_record(state, options.caller_did),
  }
  setmetatable(sandbox, { __index = _G })
  local chunk = assert(loadfile(DIR .. name .. ".lua", "t", sandbox))
  chunk()
  return sandbox.handle()
end

local function rate(prompt, value, created)
  return {
    subject = { ["$type"] = RATE_NSID .. "#subjectUri", uri = GAME_URI },
    prompt = { uri = prompt, cid = "bafy" },
    value = { ["$type"] = INTERVAL, value = value },
    createdAt = created or "2026-12-01T00:00:00Z",
  }
end

local function by_source(result, name)
  for _, source in ipairs(result.sources) do
    if source.source == name then return source end
  end
end

t.test("getScore matches Postgame entries by IGDB id, whether stored as a number or text", function()
  local state = new_state()
  add(state, "at.postgame.game", "did:a", { game = { igdbId = 1942, title = "Example" }, rating = 8, status = "played", createdAt = "2026-01-01T00:00:00Z" })
  add(state, "at.postgame.game", "did:b", { game = { igdbId = 7, title = "Other" }, rating = 2, status = "played", createdAt = "2026-01-01T00:00:00Z" })
  add(state, "at.postgame.game", "did:c", { game = { igdbId = 1, title = "Linked", identifiers = { atUri = GAME_URI } }, rating = 6, status = "played", createdAt = "2026-01-01T00:00:00Z" })
  add(state, "at.postgame.game", "did:d", { game = { igdbId = 1942, title = "Example" }, status = "wishlisted", createdAt = "2026-01-01T00:00:00Z" })

  local result = run("getScore", state, { params = { uri = GAME_URI } })
  local postgame = by_source(result, "postgame")
  t.eq(postgame.count, 2, "IGDB match and atUri match; other game and unrated excluded")
  t.eq(postgame.average, "7.0", "average of 8 and 6")

  local call
  for _, c in ipairs(state.calls) do
    if c.bind[1] == "at.postgame.game" then call = c end
  end
  t.eq(call.bind[3], "1942", "matched on the game's IGDB id as text")
end)

t.test("getScore takes a Postgame replay's latest rating once", function()
  local state = new_state()
  add(state, "at.postgame.game", "did:a", { game = { igdbId = 1942 }, rating = 4, createdAt = "2026-01-01T00:00:00Z" })
  add(state, "at.postgame.game", "did:a", { game = { igdbId = 1942 }, rating = 10, isReplay = true, createdAt = "2026-06-01T00:00:00Z" })
  local postgame = by_source(run("getScore", state, { params = { uri = GAME_URI } }), "postgame")
  t.eq(postgame.count, 1, "one person")
  t.eq(postgame.average, "10.0", "the replay's rating")
end)

t.test("getScore without an IGDB id still matches Postgame by atUri and skips Popfeed", function()
  local state = new_state()
  state.games[GAME_URI].externalIds = {}
  add(state, "at.postgame.game", "did:a", { game = { igdbId = 1942, identifiers = { atUri = GAME_URI } }, rating = 6 })
  add(state, "at.postgame.game", "did:b", { game = { igdbId = 1942 }, rating = 2 })
  add(state, "social.popfeed.feed.review", "did:c", { identifiers = { igdbId = "1942" }, rating = 8 })

  local result = run("getScore", state, { params = { uri = GAME_URI } })
  t.eq(by_source(result, "postgame").count, 1, "only the atUri match")
  t.eq(by_source(result, "popfeed").count, 0, "popfeed needs an IGDB id")
end)

t.test("getScore combines all three sources with per-prompt averages", function()
  local state = new_state()
  add(state, RATE_NSID, "did:a", rate(PROMPT.overall, 10))
  add(state, RATE_NSID, "did:a", rate(PROMPT.gameplay, 8))
  add(state, RATE_NSID, "did:b", rate(PROMPT.gameplay, 6))
  add(state, RATE_NSID, "did:b", rate("at://did:plc:elsewhere/community.lexicon.rating.prompt/x", 1))
  local wrong_scale = rate(PROMPT.overall, 3)
  wrong_scale.value["$type"] = "community.lexicon.rating.scale#ordinalValue"
  add(state, RATE_NSID, "did:c", wrong_scale)
  add(state, "at.postgame.game", "did:d", { game = { igdbId = 1942 }, rating = 6 })
  add(state, "social.popfeed.feed.review", "did:e", { identifiers = { igdbId = "1942" }, rating = 2 })
  add(state, "social.popfeed.feed.review", "did:f", { identifiers = { igdbId = "1942" }, rating = 0 })

  local result = run("getScore", state, { params = { uri = GAME_URI } })
  t.eq(by_source(result, "cartridge").count, 1, "only overall ratings on our scale count")
  t.eq(result.score.count, 3, "cartridge + postgame + popfeed, unrated popfeed excluded")
  t.eq(result.score.average, "6.0", "(10 + 6 + 2) / 3")

  t.eq(#result.prompts, 3, "every configured prompt listed")
  t.eq(result.prompts[2].key, "gameplay", "order")
  t.eq(result.prompts[2].count, 2, "gameplay count")
  t.eq(result.prompts[2].average, "7.0", "gameplay average")
  t.eq(result.prompts[3].count, 0, "unrated story listed with zero")
end)

t.test("getScore reads ratings written under the Lexicon Garden namespace too", function()
  local state = new_state()
  local garden = "garden.lexicon.avid-antelope-359377"
  local rec = rate(PROMPT.overall, 4)
  rec.subject["$type"] = garden .. ".rate#subjectUri"
  rec.value["$type"] = garden .. ".scale#intervalValue"
  add(state, garden .. ".rate", "did:a", rec)
  add(state, RATE_NSID, "did:b", rate(PROMPT.overall, 8))
  local mismatched = rate(PROMPT.overall, 2)
  mismatched.value["$type"] = "com.example.scale#intervalValue"
  add(state, RATE_NSID, "did:c", mismatched)

  local cartridge = by_source(run("getScore", state, { params = { uri = GAME_URI } }), "cartridge")
  t.eq(cartridge.count, 2, "both namespaces; a foreign value type is rejected")
  t.eq(cartridge.average, "6.0", "(4 + 8) / 2")
end)

t.test("putRatings writes the community namespace and leaves garden records alone", function()
  local state = new_state()
  local garden_uri = add(state, "garden.lexicon.avid-antelope-359377.rate", "did:me", rate(PROMPT.overall, 4))
  run("putRatings", state, { caller_did = "did:me", input = { subject = GAME_URI, ratings = { { prompt = PROMPT.overall, value = 6 } } } })
  t.eq(#state.records, 2, "a new community record beside the garden one")
  t.eq(state.records[1].uri, garden_uri, "garden record untouched")
  t.eq(state.records[2].collection, RATE_NSID, "written as community.lexicon.rating.rate")
end)

t.test("getScore for an unknown game answers the empty shape", function()
  local state = new_state()
  local result = run("getScore", state, { params = { uri = "at://did:plc:x/games.gamesgamesgamesgames.game/none" } })
  t.eq(result.score.count, 0, "count")
  t.eq(#result.sources, 3, "sources")
  t.eq(#state.calls, 0, "no queries")
end)

t.test("putRatings creates, changes in place and removes ratings", function()
  local state = new_state()
  local result = run("putRatings", state, {
    caller_did = "did:me",
    input = { subject = GAME_URI, ratings = { { prompt = PROMPT.overall, value = 7 }, { prompt = PROMPT.story, value = 4 } } },
  })
  t.eq(#result.ratings, 2, "two written")
  t.eq(#state.records, 2, "two records")
  local first = state.records[1].record
  t.eq(first.subject.uri, GAME_URI, "subject is the game's at-uri")
  t.eq(first.subject["$type"], RATE_NSID .. "#subjectUri", "as a subjectUri")
  t.eq(first.prompt.cid, "bafyoverall", "prompt pinned by cid")
  t.eq(first.value["$type"], INTERVAL, "interval value")
  t.eq(first.value.value, 7, "value")
  t.eq(first.createdAt, "2026-12-06T12:00:00Z", "createdAt")
  local overall_uri = state.records[1].uri

  run("putRatings", state, {
    caller_did = "did:me",
    input = { subject = GAME_URI, ratings = { { prompt = PROMPT.overall, value = 9 }, { prompt = PROMPT.story } } },
  })
  t.eq(#state.records, 1, "story removed")
  t.eq(state.records[1].uri, overall_uri, "overall kept its rkey")
  t.eq(state.records[1].record.value.value, 9, "overall changed")
  t.eq(state.records[1].record.createdAt, "2026-12-06T12:00:00Z", "createdAt kept")
end)

t.test("putRatings only touches the caller's own records", function()
  local state = new_state()
  add(state, RATE_NSID, "did:someone", rate(PROMPT.overall, 3))
  run("putRatings", state, {
    caller_did = "did:me",
    input = { subject = GAME_URI, ratings = { { prompt = PROMPT.overall } } },
  })
  t.eq(#state.records, 1, "someone else's rating survives")
  t.eq(#state.deleted, 0, "nothing deleted")
end)

t.test("putRatings rejects bad input before writing anything", function()
  local state = new_state()
  t.raises(function()
    run("putRatings", state, { input = { subject = GAME_URI, ratings = {} } })
  end, "unauthorized")
  t.raises(function()
    run("putRatings", state, { caller_did = "did:me", input = { subject = "at://did:plc:x/app.bsky.feed.post/1", ratings = {} } })
  end, "subject must be a game")
  t.raises(function()
    run("putRatings", state, { caller_did = "did:me", input = { subject = GAME_URI, ratings = {
      { prompt = PROMPT.overall, value = 8 }, { prompt = PROMPT.story, value = 11 },
    } } })
  end, "whole number")
  t.raises(function()
    run("putRatings", state, { caller_did = "did:me", input = { subject = GAME_URI, ratings = {
      { prompt = "at://did:plc:x/community.lexicon.rating.prompt/nope", value = 8 },
    } } })
  end, "unknown prompt")
  t.eq(#state.records, 0, "nothing written")
end)

t.test("getViewerOpinions returns the caller's ratings and is/not reviews", function()
  local state = new_state()
  add(state, RATE_NSID, "did:me", rate(PROMPT.overall, 4, "2026-01-01T00:00:00Z"))
  add(state, RATE_NSID, "did:me", rate(PROMPT.overall, 6, "2026-02-01T00:00:00Z"))
  add(state, RATE_NSID, "did:other", rate(PROMPT.gameplay, 2))
  add(state, "at.isnot.review", "did:me", { subject = { uri = GAME_URI }, tags = { { adjective = "cozy", direction = 1 } }, locale = "en" })

  local result = run("getViewerOpinions", state, { caller_did = "did:me", params = { uri = GAME_URI } })
  t.eq(#result.ratings, 1, "one prompt rated")
  t.eq(result.ratings[1].value, 6, "latest")
  t.eq(#result.isNotReviews, 1, "review")
  t.eq(result.isNotReviews[1].tags[1].adjective, "cozy", "tags")

  local anon = run("getViewerOpinions", state, { params = { uri = GAME_URI } })
  t.eq(#anon.ratings, 0, "signed out sees nothing")
end)

local function isnot_input(tags, locale)
  return {
    subject = { uri = GAME_URI, cid = "bafyclient", title = "Example", type = "video-game" },
    tags = tags,
    locale = locale,
  }
end

t.test("putIsNotReview creates one review and then updates it in place", function()
  local state = new_state()
  local first = run("putIsNotReview", state, { caller_did = "did:me", input = isnot_input({ { adjective = " Cozy ", direction = 1 } }, "en") })
  t.eq(first.action, "created", "created")
  local rec = state.records[1].record
  t.eq(rec.subject.cid, "bafygame", "the indexed game's cid wins over the client's")
  t.eq(rec.tags[1].adjective, "Cozy", "trimmed")
  t.eq(rec.locale, "en", "locale")

  local second = run("putIsNotReview", state, {
    caller_did = "did:me", now = "2026-12-07T00:00:00Z",
    input = isnot_input({ { adjective = "cozy", direction = 2 }, { adjective = "short", direction = -1 } }, "en"),
  })
  t.eq(second.action, "updated", "updated")
  t.eq(#state.records, 1, "still one record")
  t.eq(#state.records[1].record.tags, 2, "new tags")
  t.eq(state.records[1].record.updatedAt, "2026-12-07T00:00:00Z", "updatedAt bumped")
  t.eq(state.records[1].record.createdAt, "2026-12-06T12:00:00Z", "createdAt kept")
end)

t.test("putIsNotReview keeps one review per locale", function()
  local state = new_state()
  run("putIsNotReview", state, { caller_did = "did:me", input = isnot_input({ { adjective = "cozy", direction = 1 } }, "en") })
  run("putIsNotReview", state, { caller_did = "did:me", input = isnot_input({ { adjective = "gemütlich", direction = 1 } }, "de") })
  t.eq(#state.records, 2, "a second locale is a second review")
end)

t.test("putIsNotReview with no adjectives deletes the review", function()
  local state = new_state()
  run("putIsNotReview", state, { caller_did = "did:me", input = isnot_input({ { adjective = "cozy", direction = 1 } }, "en") })
  local result = run("putIsNotReview", state, { caller_did = "did:me", input = isnot_input({}, "en") })
  t.eq(result.action, "deleted", "deleted")
  t.eq(#state.records, 0, "gone")
end)

t.test("putIsNotReview validates adjectives and the subject", function()
  local state = new_state()
  t.raises(function()
    run("putIsNotReview", state, { caller_did = "did:me", input = isnot_input({ { adjective = "extraordinarily-long", direction = 1 } }) })
  end, "1 to 16")
  t.raises(function()
    run("putIsNotReview", state, { caller_did = "did:me", input = isnot_input({ { adjective = "cozy", direction = 3 } }) })
  end, "direction")
  local bad = isnot_input({ { adjective = "cozy", direction = 1 } })
  bad.subject.uri = "at://did:plc:x/games.gamesgamesgamesgames.game/missing"
  t.raises(function()
    run("putIsNotReview", state, { caller_did = "did:me", input = bad })
  end, "subject must be a game")
  t.eq(#state.records, 0, "nothing written")
end)

t.test("getAdjectives tallies only this game's reviews", function()
  local state = new_state()
  add(state, "at.isnot.review", "did:a", { subject = { uri = GAME_URI }, tags = { { adjective = "cozy", direction = 1 } } })
  add(state, "at.isnot.review", "did:b", { subject = { uri = OTHER_GAME_URI }, tags = { { adjective = "loud", direction = 1 } } })
  local result = run("getAdjectives", state, { params = { uri = GAME_URI } })
  t.eq(#result.adjectives, 1, "one adjective")
  t.eq(result.adjectives[1].adjective, "cozy", "this game's")
  t.eq(result.reviewers, 1, "one reviewer")
end)

t.report()
