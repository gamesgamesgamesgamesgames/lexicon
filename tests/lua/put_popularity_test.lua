package.path = "scripts/lua/?.lua;" .. package.path
local t = require("harness")

local HANDLER = "src/scripts/games/gamesgamesgamesgames/putPopularity.lua"

local function run_handler(caller, env)
  local calls = {}
  local sandbox = {
    caller_did = caller,
    input = { games = { { steamId = "620", ccu = 1234 } } },
    env = env or { ADMIN_DIDS = "did:plc:admin", MAINTENANCE_DIDS = " did:plc:sync , did:plc:other" },
    db = {
      raw = function(sql, bind)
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

t.test("admins may write", function()
  local ok, result = run_handler("did:plc:admin")
  t.eq(ok, true, "accepted")
  t.eq(result.upserted, 1, "upserted")
end)

t.test("the maintenance account may write", function()
  local ok, result = run_handler("did:plc:sync")
  t.eq(ok, true, "accepted")
  t.eq(result.upserted, 1, "upserted")
end)

t.test("anyone else is refused", function()
  local ok, err, calls = run_handler("did:plc:someone")
  t.eq(ok, false, "refused")
  t.eq(tostring(err):find("unauthorized", 1, true) ~= nil, true, "unauthorized error")
  t.eq(#calls, 0, "no writes")
end)

t.test("unset lists refuse everyone", function()
  local ok = run_handler("did:plc:admin", {})
  t.eq(ok, false, "refused")
end)

t.report()
