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

function handle()
  if not may_write(caller_did) then
    error("unauthorized: only admins can update popularity data")
  end

  if not input.games or #input.games == 0 then
    return { upserted = 0 }
  end

  local count = 0
  for _, game in ipairs(input.games) do
    if game.steamId and game.ccu then
      db.raw(
        "INSERT INTO game_popularity (steam_id, ccu, updated_at) VALUES ($1, $2, NOW()) ON CONFLICT (steam_id) DO UPDATE SET ccu = $2, updated_at = NOW()",
        { game.steamId, game.ccu }
      )
      count = count + 1
    end
  end

  return { upserted = count }
end
