package.path = "scripts/lua/?.lua;" .. package.path
local t = require("harness")

local HANDLER = "src/scripts/games/gamesgamesgamesgames/getGame.lua"
local GAME_URI = "at://did:plc:owner/games.gamesgamesgamesgames.game/1"
local PENTARACT_DID = "did:web:pentaract"

local function run_handler(options)
  local raw_calls = {}

  local sandbox = {
    params = options.params or {},
    caller_did = options.caller_did,
    env = { PENTARACT_DID = PENTARACT_DID, VERIFIER_DID = "" },
    db = {
      get = function(uri)
        if uri == GAME_URI then return options.game end
        if options.games and options.games[uri] then return options.games[uri] end
        return options.platforms and options.platforms[uri] or nil
      end,
      raw = function(sql, bind)
        table.insert(raw_calls, { sql = sql, bind = bind })
        if sql:find("FROM game_steam_reviews", 1, true) then
          if options.reviews_error then error(options.reviews_error) end
          return options.review_rows or {}
        end
        if sql:find("games.gamesgamesgamesgames.redirect", 1, true) then
          -- Model the query's filters: the source URI, plus the repo when the
          -- query binds one.
          local matched = {}
          for _, row in ipairs(options.redirect_rows or {}) do
            if row.record.sourceUri == bind[1] and (bind[2] == nil or row.did == bind[2]) then
              table.insert(matched, row)
            end
          end
          return matched
        end
        if sql:find("contributionPatch", 1, true) then
          -- Model the repo filter the query is supposed to carry, so a test can
          -- publish a patch from the wrong repo and see it excluded. A stub that
          -- returned every row regardless of binds would pass just as happily
          -- with the `did = $1` clause deleted.
          local matched = {}
          for _, row in ipairs(options.patch_rows or {}) do
            if (row.did or PENTARACT_DID) == bind[1] then
              table.insert(matched, row)
            end
          end
          return matched
        end
        return {}
      end,
      backlinks = function() return { records = {} } end,
    },
    json = { decode = function(value) return value end },
  }
  setmetatable(sandbox, { __index = _G })

  local chunk = assert(loadfile(HANDLER, "t", sandbox))
  chunk()
  local result = sandbox.handle()
  result.raw_calls = raw_calls
  return result
end

local function patch(changes, did)
  return {
    did = did,
    uri = "at://" .. (did or PENTARACT_DID) .. "/games.gamesgamesgamesgames.contributionPatch/1",
    record = { subject = GAME_URI, createdAt = "2026-01-01T00:00:00Z", changes = changes },
  }
end

t.test("an unpatched game returns its stored values", function()
  local result = run_handler({
    params = { uri = GAME_URI },
    game = { uri = GAME_URI, name = "Stored", summary = "Stored summary" },
  })
  t.eq(result.game.name, "Stored", "name")
end)

t.test("a patched game returns the overlaid values", function()
  local result = run_handler({
    params = { uri = GAME_URI },
    game = { uri = GAME_URI, name = "Stored", summary = "Stored summary" },
    patch_rows = { patch({ name = "Patched" }) },
  })
  t.eq(result.game.name, "Patched", "overlaid name")
  t.eq(result.game.summary, "Stored summary", "unpatched field")
  t.eq(result.game.uri, GAME_URI, "uri is the stored record's")
end)

t.test("a patch from a repo other than Pentaract is ignored", function()
  -- happyview_records indexes the whole network: anyone can publish a patch
  -- record naming someone else's game.
  local result = run_handler({
    params = { uri = GAME_URI },
    game = { uri = GAME_URI, name = "Stored" },
    patch_rows = { patch({ name = "Forged" }, "did:plc:attacker") },
  })
  t.eq(result.game.name, "Stored", "forged patch has no effect")

  local patch_call = nil
  for _, call in ipairs(result.raw_calls) do
    if call.sql:find("contributionPatch", 1, true) then
      patch_call = call
    end
  end
  t.truthy(patch_call, "a patch query ran")
  t.truthy(patch_call.sql:find("did = $1", 1, true), "the query carries the repo filter")
  t.eq(patch_call.bind[1], PENTARACT_DID, "bound to the Pentaract DID")
end)

t.test("the overlay does not write back into the stored record", function()
  -- resolve_release_platforms fills release.platform in place. It must only
  -- ever see the overlay's own copy: db.get hands back the row HappyView
  -- holds, and the detail build is a read.
  local stored = {
    uri = GAME_URI,
    name = "Stored",
    releases = { { platformUri = "at://did:plc:p/games.gamesgamesgamesgames.platform/1" } },
  }
  local result = run_handler({
    params = { uri = GAME_URI },
    game = stored,
    platforms = { ["at://did:plc:p/games.gamesgamesgamesgames.platform/1"] = { name = "Switch" } },
  })

  t.eq(result.game.releases[1].platform, "Switch", "the view resolved the platform name")
  t.eq(stored.releases[1].platform, nil, "the stored record was left alone")
  t.eq(stored.name, "Stored", "and so was every other stored field")
end)

t.test("a patch that replaces releases leaves the stored releases alone", function()
  local stored = {
    uri = GAME_URI,
    name = "Stored",
    releases = { { platformUri = "at://did:plc:p/games.gamesgamesgamesgames.platform/1" } },
  }
  local result = run_handler({
    params = { uri = GAME_URI },
    game = stored,
    platforms = {
      ["at://did:plc:p/games.gamesgamesgamesgames.platform/1"] = { name = "Switch" },
      ["at://did:plc:p/games.gamesgamesgamesgames.platform/2"] = { name = "Steam Deck" },
    },
    patch_rows = {
      patch({ releases = { { platformUri = "at://did:plc:p/games.gamesgamesgamesgames.platform/2" } } }),
    },
  })

  t.eq(result.game.releases[1].platform, "Steam Deck", "the patched release resolved")
  t.eq(#stored.releases, 1, "the stored releases array is untouched")
  t.eq(stored.releases[1].platformUri, "at://did:plc:p/games.gamesgamesgamesgames.platform/1", "still the stored platform")
  t.eq(stored.releases[1].platform, nil, "and nothing was written into it")
end)

local OLD_URI = "at://did:plc:old/games.gamesgamesgamesgames.game/1"

local function redirect(did)
  return {
    did = did,
    record = { sourceUri = OLD_URI, targetUri = GAME_URI },
  }
end

t.test("a redirect from the source record's repo is followed", function()
  local result = run_handler({
    params = { uri = OLD_URI },
    game = { uri = GAME_URI, name = "Moved" },
    redirect_rows = { redirect("did:plc:old") },
  })
  t.eq(result.game.name, "Moved", "resolved to the target")
  t.eq(result.game.redirectedFrom, OLD_URI, "redirectedFrom")
end)

t.test("a redirect from another repo is not followed", function()
  local result = run_handler({
    params = { uri = OLD_URI },
    game = { uri = GAME_URI, name = "Moved" },
    games = { [OLD_URI] = { uri = OLD_URI, name = "Original" } },
    redirect_rows = { redirect("did:plc:other") },
  })
  t.eq(result.game.name, "Original", "stayed on the source record")
  t.eq(result.game.redirectedFrom, nil, "no redirectedFrom")

  local redirect_call = nil
  for _, call in ipairs(result.raw_calls) do
    if call.sql:find("games.gamesgamesgamesgames.redirect", 1, true) then
      redirect_call = call
    end
  end
  t.truthy(redirect_call, "a redirect query ran")
  t.truthy(redirect_call.sql:find("did = $2", 1, true), "the query carries the repo filter")
  t.eq(redirect_call.bind[2], "did:plc:old", "bound to the source URI's DID")
end)

t.test("a missing game is still nil", function()
  local result = run_handler({ params = { uri = "at://did:plc:owner/games.gamesgamesgamesgames.game/missing" } })
  t.eq(result.game, nil, "nil game")
end)

-- externalReviews (HAP-674) ------------------------------------------------

local STEAM_GAME = { uri = GAME_URI, name = "Portal 2", externalIds = { steam = "620" } }

local function review_row(overrides)
  local row = {
    review_score_label = "Overwhelmingly Positive",
    review_score = 9,
    review_count = 393800,
    percent_positive = 98,
    reviews_updated_at = "2026-12-06T02:00:00Z",
    reviews_fresh = 1,
    metacritic_score = 95,
    metacritic_url = "https://www.metacritic.com/game/pc/portal-2",
    metacritic_fresh = 1,
  }
  for k, v in pairs(overrides or {}) do row[k] = v end
  return row
end

local function review_query(result)
  for _, call in ipairs(result.raw_calls) do
    if call.sql:find("FROM game_steam_reviews", 1, true) then return call end
  end
end

t.test("a game with stored scores returns them as externalReviews", function()
  local result = run_handler({ params = { uri = GAME_URI }, game = STEAM_GAME, review_rows = { review_row() } })
  local ext = result.game.externalReviews
  t.eq(ext.steam.steamId, "620", "steam id")
  t.eq(ext.steam.scoreLabel, "Overwhelmingly Positive", "label")
  t.eq(ext.steam.score, 9, "score")
  t.eq(ext.steam.count, 393800, "count")
  t.eq(ext.steam.percentPositive, 98, "percent")
  t.eq(ext.steam.updatedAt, "2026-12-06T02:00:00Z", "updatedAt")
  t.eq(ext.metacritic.score, 95, "metascore")
  t.eq(ext.metacritic.url, "https://www.metacritic.com/game/pc/portal-2", "metacritic url")
  t.eq(review_query(result).bind[1], "620", "looked up by the Steam app ID")
end)

t.test("stale parts are left out", function()
  local result = run_handler({ params = { uri = GAME_URI }, game = STEAM_GAME, review_rows = { review_row({ reviews_fresh = 0 }) } })
  t.eq(result.game.externalReviews.steam, nil, "stale Steam summary")
  t.eq(result.game.externalReviews.metacritic.score, 95, "fresh Metascore stays")

  result = run_handler({ params = { uri = GAME_URI }, game = STEAM_GAME, review_rows = { review_row({ reviews_fresh = 0, metacritic_fresh = 0 }) } })
  t.eq(result.game.externalReviews, nil, "nothing fresh, no externalReviews")
end)

t.test("a cleared Metascore is left out", function()
  local row = review_row()
  row.metacritic_score = nil
  row.metacritic_url = nil
  local result = run_handler({ params = { uri = GAME_URI }, game = STEAM_GAME, review_rows = { row } })
  t.eq(result.game.externalReviews.metacritic, nil, "no Metascore")
  t.eq(result.game.externalReviews.steam.count, 393800, "Steam summary stays")
end)

t.test("a game without a Steam ID does not query scores", function()
  local result = run_handler({ params = { uri = GAME_URI }, game = { uri = GAME_URI, name = "Ocarina of Time" } })
  t.eq(result.game.externalReviews, nil, "no externalReviews")
  t.eq(review_query(result), nil, "no query")
end)

t.test("a malformed Steam ID does not query scores", function()
  local result = run_handler({ params = { uri = GAME_URI }, game = { uri = GAME_URI, name = "X", externalIds = { steam = "620; DROP" } } })
  t.eq(review_query(result), nil, "no query")
end)

t.test("a failing score lookup still returns the game", function()
  local result = run_handler({
    params = { uri = GAME_URI },
    game = STEAM_GAME,
    reviews_error = 'relation "game_steam_reviews" does not exist',
  })
  t.eq(result.game.name, "Portal 2", "game still returned")
  t.eq(result.game.externalReviews, nil, "no externalReviews")
end)

t.report()
