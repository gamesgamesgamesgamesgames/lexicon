package.path = "scripts/lua/?.lua;" .. package.path
local t = require("harness")

local HANDLER = "src/scripts/games/gamesgamesgamesgames/putSteamReviews.lua"
local ADMIN = "did:plc:admin"

local created = 0

local function run_handler(games, caller)
  local calls = {}
  local sandbox = {
    caller_did = caller or ADMIN,
    input = { games = games },
    env = { ADMIN_DIDS = " " .. ADMIN .. " ,did:plc:other", MAINTENANCE_DIDS = "did:plc:sync" },
    db = {
      raw = function(sql, bind)
        if sql:find("CREATE TABLE IF NOT EXISTS game_steam_reviews", 1, true) then
          created = created + 1
          return {}
        end
        table.insert(calls, { sql = sql, bind = bind })
        return {}
      end,
    },
  }
  setmetatable(sandbox, { __index = _G })
  local chunk = assert(loadfile(HANDLER, "t", sandbox))
  chunk()
  local ok, result = pcall(sandbox.handle)
  return ok, result, calls
end

local REVIEWS = { scoreLabel = "Very Positive", score = 8, count = 320578, percentPositive = 94 }
local METACRITIC = { score = 95, url = "https://www.metacritic.com/game/pc/portal-2" }

t.test("only admins may write", function()
  local ok, err, calls = run_handler({ { steamId = "620", reviews = REVIEWS } }, "did:plc:someone")
  t.eq(ok, false, "refused")
  t.eq(tostring(err):find("unauthorized", 1, true) ~= nil, true, "unauthorized error")
  t.eq(#calls, 0, "no writes")
end)

t.test("the maintenance account may write", function()
  local ok, result, calls = run_handler({ { steamId = "620", reviews = REVIEWS } }, "did:plc:sync")
  t.eq(ok, true, "accepted")
  t.eq(result.upserted, 1, "upserted")
  t.eq(#calls, 1, "one write")
end)

t.test("an admin call creates the table first; a refused one does not", function()
  created = 0
  run_handler({ { steamId = "620", reviews = REVIEWS } }, "did:plc:someone")
  t.eq(created, 0, "no DDL for a refused caller")
  run_handler({ { steamId = "620", reviews = REVIEWS } })
  t.eq(created, 1, "created once per call")
end)

t.test("an empty batch writes nothing", function()
  local ok, result, calls = run_handler({})
  t.eq(ok, true, "ok")
  t.eq(result.upserted, 0, "upserted")
  t.eq(#calls, 0, "no writes")
end)

t.test("reviews upsert only the review columns", function()
  local _, result, calls = run_handler({ { steamId = "3527290", reviews = REVIEWS } })
  t.eq(result.upserted, 1, "upserted")
  t.eq(#calls, 1, "one write")
  t.eq(calls[1].sql:find("metacritic", 1, true), nil, "Metacritic columns untouched")
  t.eq(calls[1].bind[1], "3527290", "steam id")
  t.eq(calls[1].bind[2], "Very Positive", "label")
  t.eq(calls[1].bind[4], 320578, "count")
  t.eq(calls[1].bind[5], 94, "percent")
end)

t.test("a Metascore upserts only the Metacritic columns", function()
  local _, result, calls = run_handler({ { steamId = "620", metacritic = METACRITIC } })
  t.eq(result.upserted, 1, "upserted")
  t.eq(#calls, 1, "one write")
  t.eq(calls[1].sql:find("review_", 1, true), nil, "review columns untouched")
  t.eq(calls[1].bind[2], 95, "score")
  t.eq(calls[1].bind[3], METACRITIC.url, "url")
end)

t.test("an empty metacritic object clears the stored score", function()
  local _, result, calls = run_handler({ { steamId = "620", metacritic = {} } })
  t.eq(result.upserted, 1, "upserted")
  t.eq(calls[1].sql:find("metacritic_score = NULL", 1, true) ~= nil, true, "cleared")
  t.eq(#calls[1].bind, 1, "binds only the steam id")
end)

t.test("a Metacritic link to anywhere else is stored as no score", function()
  for _, url in ipairs({
    "https://example.com/game",
    "http://www.metacritic.com/game/pc/x",
    "https://www.metacritic.com.evil.example/x",
    "javascript:alert(1)",
  }) do
    local _, _, calls = run_handler({ { steamId = "620", metacritic = { score = 80, url = url } } })
    t.eq(calls[1].sql:find("metacritic_score = NULL", 1, true) ~= nil, true, "cleared for " .. url)
  end
end)

t.test("both parts in one entry write twice and count once", function()
  local _, result, calls = run_handler({ { steamId = "620", reviews = REVIEWS, metacritic = METACRITIC } })
  t.eq(result.upserted, 1, "upserted")
  t.eq(#calls, 2, "two writes")
end)

t.test("invalid entries and parts are skipped, not fatal", function()
  local bad_reviews = {}
  for k, v in pairs(REVIEWS) do bad_reviews[k] = v end
  bad_reviews.percentPositive = 101
  local ok, result, calls = run_handler({
    { steamId = "abc", reviews = REVIEWS },
    { steamId = "1", reviews = bad_reviews },
    { steamId = "2", reviews = { scoreLabel = "", score = 8, count = 1, percentPositive = 50 } },
    { steamId = "3", reviews = { scoreLabel = "Mixed", score = 5, count = 0, percentPositive = 50 } },
    { steamId = "4" },
    { steamId = "5", reviews = REVIEWS },
  })
  t.eq(ok, true, "batch ok")
  t.eq(result.upserted, 1, "only the valid entry")
  t.eq(#calls, 1, "one write")
  t.eq(calls[1].bind[1], "5", "the valid entry")
end)

t.report()
