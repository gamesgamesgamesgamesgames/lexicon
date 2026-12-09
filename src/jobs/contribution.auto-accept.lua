-- Applies contributions from trusted automated accounts (AUTO_ACCEPT_DIDS, e.g.
-- the IGDB sync account) to the Pentaract catalogue without a moderator.
--
-- createContribution queues one of these per contribution from such an
-- account. An admin can also queue a sweep through autoAcceptContributions to
-- drain contributions that were never applied, or to retry ones whose job
-- failed. HappyView does not retry failed jobs on its own.
--
-- Input:
--   uri, cid        apply a single contribution
--   sweep = true    process pending contributions: deferrals that are due
--                   first, then the rest oldest first. Contributions the job
--                   would only skip (owned, non-game or vanished subjects,
--                   incomplete newGames) and deferrals not yet due are left out
--                   of the window. A full window chains a follow-up job that
--                   continues after its cursor, so a sweep always drains.
--     limit         window size per job (default 500, max 5000)
--     after         resume from the `after` cursor a previous sweep reported
--     author        only this auto-accept account's contributions
--     continued     set on chained jobs, which skip the deferral phase
--     since         skip contributions created before this datetime; defaults
--                   to env.AUTO_ACCEPT_SWEEP_SINCE (unset: no cutoff). Sweeps
--                   only; a single-contribution job ignores it.
--   writes          "full" (game + verification + review, the default) or
--                   "minimal" (game + review). Falls back to
--                   env.AUTO_ACCEPT_WRITES, then "full".
--   dryRun          report what would happen without writing anything
--
-- Every contribution this job finishes gets a review in the Pentaract repo:
-- approved when it was applied or already matched, denied when a newer
-- contribution from the same account for the same game superseded it. The
-- review is the marker every pending check keys on (listContributions,
-- createContribution's limit, the sweep), so "minimal" still writes it; only
-- the verification, which credits the contributor, is optional. Contributions
-- the job declines to touch (human authors, owned games) get no review and
-- stay pending.
--
-- Media: a PDS refuses a record that references a blob it does not hold. When
-- that happens nothing is applied and the contribution stays pending
-- ("deferred"), tracked in the contribution_deferrals table. It is retried no
-- sooner than AUTO_ACCEPT_MEDIA_RETRY_HOURS (default 6) later ("waiting" until
-- then). After AUTO_ACCEPT_MEDIA_MAX_ATTEMPTS (default 3) deferred attempts,
-- or AUTO_ACCEPT_MEDIA_MAX_DAYS (default 7) after the first, whichever comes
-- first, the full change is tried once more and, only if the blobs are still
-- missing, applied without its media and approved with the reason "media
-- unavailable in catalogue repo".
--
-- Note: IGDB is treated as authoritative for the fields it sends. An accepted
-- IGDB contribution overwrites those fields on a Pentaract game, including
-- values a moderator approved from a human contribution earlier.
--
-- Safety:
--   * The Pentaract linked-repo grant is checked before anything is written, so
--     a dead grant fails the job with nothing applied.
--   * Only reviews written by the Pentaract repo count. Anyone can publish a
--     contributionReview record, so a review from any other repo is ignored.
--   * A contribution is superseded, never applied, when the same account has
--     a newer one for the same game (or the same IGDB id for a new game).
--     Sweeps also run oldest first, and a deferred contribution applies
--     nothing until it applies in full. Old data cannot land over new.
--   * The game is the only write that changes catalogue data: a single put
--     guarded by swap_cid, or a create at a deterministic rkey. The
--     verification and review follow it. If one of them fails, a rerun finds
--     the game already matching, writes only what is missing, and stops.

local GAME_COLLECTION = "games.gamesgamesgamesgames.game"
local CONTRIBUTION_COLLECTION = "games.gamesgamesgamesgames.contribution"
local REVIEW_COLLECTION = "games.gamesgamesgamesgames.contributionReview"
local VERIFICATION_COLLECTION = "games.gamesgamesgamesgames.contributionVerification"

-- Same list as reviewContribution: `changes` is an unknown-typed blob and
-- linked-repo writes are not validated against the game lexicon.
local GAME_FIELDS = {
  "name", "summary", "applicationType", "genres", "modes", "themes",
  "playerPerspectives", "releases", "media", "parent", "storyline", "keywords",
  "websites", "videos", "alternativeNames", "timeToBeat", "ageRatings",
  "languageSupports", "multiplayerModes", "engines", "externalIds",
  "description", "descriptionFacets", "systemRequirements", "platformFeatures",
}

local DEFAULT_SWEEP_LIMIT = 500
local MAX_SWEEP_LIMIT = 5000

local function parse_did_list(raw)
  local dids = {}
  for d in (raw or ""):gmatch("[^,]+") do
    local trimmed = d:match("^%s*(.-)%s*$")
    if trimmed ~= "" then
      dids[trimmed] = true
    end
  end
  return dids
end

local AUTO_ACCEPT_DIDS = parse_did_list(env.AUTO_ACCEPT_DIDS)

local function auto_accept_did_list()
  local list = {}
  for d, _ in pairs(AUTO_ACCEPT_DIDS) do
    table.insert(list, d)
  end
  table.sort(list)
  return list
end

local function did_of(uri)
  return uri and uri:match("^at://([^/]+)/")
end

local function collection_of(uri)
  return uri and uri:match("^at://[^/]+/([^/]+)/")
end

local function rkey_of(uri)
  return uri and uri:match("/([^/]+)$")
end

-- Errors that mean the grant itself is unusable. A sweep stops on these
-- instead of marking every remaining contribution as failed.
local function is_grant_error(err)
  local s = tostring(err)
  return s:find("needs reauthorization", 1, true)
    or s:find("has not been authorized", 1, true)
    or s:find("no linked repo grant", 1, true)
    or s:find("is gone", 1, true)
end

local function is_missing_blob_error(err)
  local s = tostring(err)
  return s:find("BlobNotFound", 1, true) or s:find("Could not find blob", 1, true)
end

local function pentaract_repo()
  local did = env.PENTARACT_DID
  if not did or did == "" then
    error("PENTARACT_DID is not configured")
  end
  local repo = linked_repos.get(did)
  if not repo then
    error("no linked repo grant for " .. did .. " — an admin must link that account")
  end
  if repo.status ~= "active" then
    error("linked repo " .. did .. " needs reauthorization (status " .. tostring(repo.status) .. ")")
  end
  return repo
end

-- Structural equality for decoded JSON. Key order does not matter; an empty
-- array and an empty object compare equal, which is fine for game fields.
local function deep_equal(a, b)
  if a == b then
    return true
  end
  if type(a) ~= "table" or type(b) ~= "table" then
    return false
  end
  for k, v in pairs(a) do
    if not deep_equal(v, b[k]) then
      return false
    end
  end
  for k, _ in pairs(b) do
    if a[k] == nil then
      return false
    end
  end
  return true
end

-- externalIds is a map of services to ids. IGDB only knows some services, so
-- its ids are merged over the stored ones instead of replacing them (a Twitch
-- id resolved by createGame, say, must survive an IGDB update).
local function merge_external_ids(incoming, stored)
  if type(incoming) ~= "table" or type(stored) ~= "table" then
    return incoming
  end
  local merged = {}
  for k, v in pairs(stored) do
    merged[k] = v
  end
  for k, v in pairs(incoming) do
    merged[k] = v
  end
  return merged
end

-- The fields of `changes` that differ from `current`, in GAME_FIELDS order.
local function effective_changes(changes, current)
  local out, fields = {}, {}
  for _, field in ipairs(GAME_FIELDS) do
    local v = changes[field]
    if field == "externalIds" then
      v = merge_external_ids(v, current[field])
    end
    if v ~= nil and not deep_equal(v, current[field]) then
      out[field] = v
      table.insert(fields, field)
    end
  end
  return out, fields
end

-- Accented Latin letters, grouped by the plain letter each one decomposes to
-- (its Unicode NFD form without the combining marks). Slugs fold them the
-- way the sync's old slugify did: "Löwenzahn" becomes "lowenzahn". The last
-- lines are letters with no decomposition, spelled out: "Straße" becomes
-- "strasse", "Łódź" becomes "lodz".
local ACCENT_FOLD = {}
for letter, accented in ([[
a ÀÁÂÃÄÅàáâãäåĀāĂăĄąǍǎǞǟǠǡǺǻȀȁȂȃȦȧḀḁẠạẢảẤấẦầẨẩẪẫẬậẮắẰằẲẳẴẵẶặ
b ḂḃḄḅḆḇ
c ÇçĆćĈĉĊċČčḈḉ
d ĎďḊḋḌḍḎḏḐḑḒḓ
e ÈÉÊËèéêëĒēĔĕĖėĘęĚěȄȅȆȇȨȩḔḕḖḗḘḙḚḛḜḝẸẹẺẻẼẽẾếỀềỂểỄễỆệ
f Ḟḟ
g ĜĝĞğĠġĢģǦǧǴǵḠḡ
h ĤĥȞȟḢḣḤḥḦḧḨḩḪḫẖ
i ÌÍÎÏìíîïĨĩĪīĬĭĮįİǏǐȈȉȊȋḬḭḮḯỈỉỊị
j Ĵĵǰ
k ĶķǨǩḰḱḲḳḴḵ
l ĹĺĻļĽľḶḷḸḹḺḻḼḽ
m ḾḿṀṁṂṃ
n ÑñŃńŅņŇňǸǹṄṅṆṇṈṉṊṋ
o ÒÓÔÕÖòóôõöŌōŎŏŐőƠơǑǒǪǫǬǭȌȍȎȏȪȫȬȭȮȯȰȱṌṍṎṏṐṑṒṓỌọỎỏỐốỒồỔổỖỗỘộỚớỜờỞởỠỡỢợ
p ṔṕṖṗ
r ŔŕŖŗŘřȐȑȒȓṘṙṚṛṜṝṞṟ
s ŚśŜŝŞşŠšȘșṠṡṢṣṤṥṦṧṨṩ
t ŢţŤťȚțṪṫṬṭṮṯṰṱẗ
u ÙÚÛÜùúûüŨũŪūŬŭŮůŰűŲųƯưǓǔǕǖǗǘǙǚǛǜȔȕȖȗṲṳṴṵṶṷṸṹṺṻỤụỦủỨứỪừỬửỮữỰự
v ṼṽṾṿ
w ŴŵẀẁẂẃẄẅẆẇẈẉẘ
x ẊẋẌẍ
y ÝýÿŶŷŸȲȳẎẏẙỲỳỴỵỶỷỸỹ
z ŹźŻżŽžẐẑẒẓẔẕ
ae Ææ
d Đđ
l Łł
o Øø
oe Œœ
ss ß
th Þþ
]]):gmatch("(%a+) (%S+)") do
  for ch in accented:gmatch("[\xC2-\xF4][\x80-\xBF]*") do
    ACCENT_FOLD[ch] = letter
  end
end

local function generate_slug(str)
  if not str or str == "" then
    return nil
  end
  local slug = (str:gsub("[\xC2-\xF4][\x80-\xBF]*", ACCENT_FOLD)):lower()
  slug = slug:gsub("[^%w%s%-]", "")
  slug = slug:gsub("%s+", "-")
  slug = slug:gsub("%-+", "-")
  slug = slug:gsub("^%-+", ""):gsub("%-+$", "")
  if slug == "" then
    return nil
  end
  return slug
end

-- Like reviewContribution's assign_slug: a taken slug gets a numeric suffix
-- rather than being repointed. Reruns reuse the slug already assigned to uri.
-- Returns the slug and whether this call inserted it.
local function assign_slug(name, uri)
  local owned = db.raw("SELECT slug FROM slugs WHERE uri = $1 ORDER BY length(slug), slug LIMIT 1", { uri })
  if owned and #owned > 0 then
    return owned[1].slug, false
  end

  local base = generate_slug(name)
  if not base then
    return nil, false
  end

  local slug, n = base, 1
  while true do
    local rows = db.raw("SELECT uri FROM slugs WHERE slug = $1 LIMIT 1", { slug })
    if not rows or #rows == 0 then
      break
    end
    n = n + 1
    slug = base .. "-" .. n
  end

  db.raw("INSERT INTO slugs (slug, uri) VALUES ($1, $2) ON CONFLICT (slug) DO NOTHING", { slug, uri })
  return slug, true
end

-- The game as it is on the catalogue PDS right now, read through the linked
-- repo. HappyView's index can lag the PDS (on 2026-11-15 about 0.5% of
-- catalogue games had an older version indexed), and diffing against or
-- swapping on a stale version fails, or worse, reasons about old data. Nil
-- only when the PDS says the record doesn't exist; any other failure errors,
-- so the job fails cleanly and the contribution stays pending. There is no
-- fallback to the index.
local function read_game(pentaract, uri)
  local ok, res = pcall(function()
    return pentaract:call("com.atproto.repo.getRecord", {
      params = { repo = did_of(uri), collection = collection_of(uri), rkey = rkey_of(uri) },
    })
  end)
  if not ok then
    local msg = tostring(res)
    if msg:find("RecordNotFound", 1, true) or msg:find("Could not locate record", 1, true) then
      return nil
    end
    error("could not read " .. uri .. " from the catalogue PDS: " .. msg)
  end
  if type(res) ~= "table" or type(res.value) ~= "table" or not res.cid then
    error("the catalogue PDS returned no record for " .. uri)
  end
  return { uri = res.uri or uri, cid = res.cid, record = res.value }
end

local function load_record(uri)
  local rows = db.raw("SELECT uri, cid, record FROM happyview_records WHERE uri = $1 LIMIT 1", { uri })
  if not rows or #rows == 0 then
    return nil
  end
  return { uri = rows[1].uri, cid = rows[1].cid, record = json.decode(rows[1].record) }
end

-- Whether the Pentaract repo already holds a `collection` record for this
-- contribution. Records in any other repo do not count.
local function pentaract_has(collection, contribution_uri)
  local rows = db.raw(
    "SELECT uri FROM happyview_records WHERE collection = $1 AND did = $2 " ..
    "AND record::jsonb->'contribution'->>'uri' = $3 LIMIT 1",
    { collection, env.PENTARACT_DID, contribution_uri }
  )
  return rows and #rows > 0
end

local function resolve_igdb(igdb_id)
  if not igdb_id or igdb_id == "" then
    return nil
  end
  local rows = db.raw(
    "SELECT uri FROM external_ids WHERE service = 'igdb' AND external_id = $1 LIMIT 1",
    { tostring(igdb_id) }
  )
  if rows and #rows > 0 then
    return rows[1].uri
  end
  return nil
end

-- A newer contribution from the same author for the same game, if any.
-- "Newer" is by the record's createdAt, then uri, the order sweeps use.
-- Corrections are full diffs against the stored game, so the author's newest
-- one carries everything its older pending ones would have changed. Another
-- account's contribution carries its own fields, not this one's, so it never
-- supersedes.
local function newer_contribution(c, contribution_uri, author)
  local created = c.createdAt or ""
  local rows
  if c.subject and c.subject ~= "" then
    rows = db.raw(
      "SELECT uri FROM happyview_records " ..
      "WHERE collection = 'games.gamesgamesgamesgames.contribution' " ..
      "AND did = $1 " ..
      "AND record::jsonb->>'subject' = $2 " ..
      "AND (COALESCE(record::jsonb->>'createdAt', ''), uri) > ($3, $4) " ..
      "ORDER BY record::jsonb->>'createdAt' DESC LIMIT 1",
      { author, c.subject, created, contribution_uri }
    )
  else
    local igdb = c.changes and c.changes.externalIds and c.changes.externalIds.igdb
    if not igdb or igdb == "" then
      return nil
    end
    rows = db.raw(
      "SELECT uri FROM happyview_records " ..
      "WHERE collection = 'games.gamesgamesgamesgames.contribution' " ..
      "AND did = $1 " ..
      "AND record::jsonb->>'contributionType' = 'newGame' " ..
      "AND record::jsonb->'changes'->'externalIds'->>'igdb' = $2 " ..
      "AND (COALESCE(record::jsonb->>'createdAt', ''), uri) > ($3, $4) " ..
      "ORDER BY record::jsonb->>'createdAt' DESC LIMIT 1",
      { author, tostring(igdb), created, contribution_uri }
    )
  end
  if rows and #rows > 0 then
    return rows[1].uri
  end
  return nil
end

-- Media deferral state lives in the `contribution_deferrals` table (created by
-- the deploy DDL, not by this script). A contribution whose media blobs are
-- missing from the catalogue repo is retried no more often than every
-- AUTO_ACCEPT_MEDIA_RETRY_HOURS, and after AUTO_ACCEPT_MEDIA_MAX_ATTEMPTS
-- failed attempts or AUTO_ACCEPT_MEDIA_MAX_DAYS since the first one,
-- whichever comes first, it is applied without its media.
local function config_number(name, fallback)
  local v = tonumber(env[name])
  if v and v > 0 then
    return v
  end
  return fallback
end

local function media_limits()
  return config_number("AUTO_ACCEPT_MEDIA_MAX_ATTEMPTS", 3),
    config_number("AUTO_ACCEPT_MEDIA_MAX_DAYS", 7),
    config_number("AUTO_ACCEPT_MEDIA_RETRY_HOURS", 6)
end

local function load_deferral(uri)
  local rows = db.raw(
    "SELECT attempts, " ..
    -- EXTRACT returns numeric, which db.raw cannot decode; cast to float8.
    "(EXTRACT(EPOCH FROM (now() - first_deferred_at)) / 86400)::float8 AS age_days, " ..
    "(EXTRACT(EPOCH FROM (now() - last_attempt_at)) / 3600)::float8 AS since_hours " ..
    "FROM contribution_deferrals WHERE uri = $1",
    { uri }
  )
  if not rows or #rows == 0 then
    return nil
  end
  return {
    attempts = tonumber(rows[1].attempts) or 0,
    age_days = tonumber(rows[1].age_days) or 0,
    since_hours = tonumber(rows[1].since_hours) or 0,
  }
end

local function record_deferral(uri, err)
  db.raw(
    "INSERT INTO contribution_deferrals (uri, attempts, first_deferred_at, last_attempt_at, last_error) " ..
    "VALUES ($1, 1, now(), now(), $2) " ..
    "ON CONFLICT (uri) DO UPDATE SET attempts = contribution_deferrals.attempts + 1, " ..
    "last_attempt_at = now(), last_error = $2",
    { uri, tostring(err):sub(1, 500) }
  )
end

local function clear_deferral(uri)
  db.raw("DELETE FROM contribution_deferrals WHERE uri = $1", { uri })
end

-- Game record keys are "any", so a new game gets a key derived from its IGDB
-- id (or the contribution's own key). A rerun after a partial failure then
-- finds the game it already created instead of creating a second one.
local function new_game_rkey(changes, contribution_uri)
  local igdb = changes.externalIds and changes.externalIds.igdb
  if igdb and tostring(igdb):match("^[%w]+$") then
    return "igdb-" .. tostring(igdb)
  end
  return rkey_of(contribution_uri)
end

local function contains(list, value)
  for _, v in ipairs(list) do
    if v == value then
      return true
    end
  end
  return false
end

local function write_review(pentaract, ref, author, status, reason)
  -- Narrows the race with a concurrent job on the same contribution; the
  -- caller handles the rest.
  if pentaract_has(REVIEW_COLLECTION, ref.uri) then
    return false
  end
  pentaract:create_record({
    collection = REVIEW_COLLECTION,
    record = {
      ["$type"] = REVIEW_COLLECTION,
      contribution = ref,
      status = status,
      reviewedBy = author,
      reason = reason,
      createdAt = now(),
    },
  })
  return true
end

local function verify(pentaract, ref, author, subject, contribution_type, opts)
  if opts.writes == "full" and not pentaract_has(VERIFICATION_COLLECTION, ref.uri) then
    pentaract:create_record({
      collection = VERIFICATION_COLLECTION,
      record = {
        ["$type"] = VERIFICATION_COLLECTION,
        contribution = ref,
        contributor = author,
        subject = subject,
        contributionType = contribution_type,
        acceptedBy = "mod",
        createdAt = now(),
      },
    })
  end
end

local function without_media(fields)
  local rest = {}
  for _, f in ipairs(fields) do
    if f ~= "media" then
      table.insert(rest, f)
    end
  end
  return rest
end

local function process(contribution_uri, opts)
  local pentaract = opts.pentaract
  local author = did_of(contribution_uri)

  if collection_of(contribution_uri) ~= CONTRIBUTION_COLLECTION then
    return { status = "skipped", reason = "not a contribution uri" }
  end
  if not AUTO_ACCEPT_DIDS[author] then
    return { status = "skipped", reason = "author is not an auto-accept account" }
  end

  local contribution = load_record(contribution_uri)
  if not contribution then
    return { status = "skipped", reason = "contribution not indexed" }
  end
  if opts.cid and opts.cid ~= "" and opts.cid ~= contribution.cid then
    return { status = "skipped", reason = "contribution cid changed since it was queued" }
  end
  if pentaract_has(REVIEW_COLLECTION, contribution_uri) then
    return { status = "skipped", reason = "already reviewed" }
  end

  local c = contribution.record
  local changes = c.changes or {}
  local ref = { uri = contribution_uri, cid = contribution.cid }
  local subject = c.subject
  local is_new_game = subject == nil or subject == ""
  local result = { status = "applied", contributionType = c.contributionType }

  -- A newGame for a game the catalogue already has (an earlier run, or another
  -- contribution for the same IGDB game) becomes an update.
  local create_rkey
  if is_new_game then
    local igdb = changes.externalIds and changes.externalIds.igdb
    subject = resolve_igdb(igdb)
    if not subject then
      create_rkey = new_game_rkey(changes, contribution_uri)
      local candidate = "at://" .. pentaract.did .. "/" .. GAME_COLLECTION .. "/" .. create_rkey
      if read_game(pentaract, candidate) then
        subject = candidate
        create_rkey = nil
      end
    end
  end

  -- Ownership and subject checks come before anything that writes, including
  -- the supersede review: a contribution to an owned game belongs to the
  -- owner's queue and gets no Pentaract review from here.
  if subject then
    if did_of(subject) ~= pentaract.did then
      return { status = "skipped", reason = "subject is not in the Pentaract repo" }
    end
    if collection_of(subject) ~= GAME_COLLECTION then
      return { status = "skipped", reason = "subject is not a game" }
    end
  end

  -- The no-op and supersede checks below, the diff and the swap all work from
  -- this PDS read, never from the index.
  local current, diff, fields
  if not create_rkey then
    current = read_game(pentaract, subject)
    if not current then
      return { status = "skipped", reason = "subject game not found: " .. subject }
    end
    diff, fields = effective_changes(changes, current.record)
    result.fields = fields
    result.subject = subject

    -- Already matching, whether from an earlier run of this job whose review
    -- write failed or by coincidence: approve, never deny.
    if #fields == 0 then
      result.status = "noop"
      if not opts.dry_run then
        clear_deferral(contribution_uri)
        write_review(pentaract, ref, author, "approved", "Auto-accepted: the game already matches this contribution.")
      end
      return result
    end
  end

  local newer = newer_contribution(c, contribution_uri, author)
  if newer then
    if not opts.dry_run then
      clear_deferral(contribution_uri)
      write_review(pentaract, ref, author, "denied", "Superseded by a newer contribution: " .. newer)
    end
    return { status = "superseded", supersededBy = newer, subject = subject }
  end

  -- Media deferral: a contribution whose media blobs were missing is not
  -- retried until AUTO_ACCEPT_MEDIA_RETRY_HOURS have passed, which gives the
  -- sync a chance to mirror them.
  local deferral = load_deferral(contribution_uri)
  local max_attempts, max_days, retry_hours = media_limits()
  local give_up_media = deferral ~= nil and (deferral.attempts >= max_attempts or deferral.age_days >= max_days)
  if deferral and not give_up_media and deferral.since_hours < retry_hours then
    return { status = "waiting", reason = "media retry not due yet", attempts = deferral.attempts }
  end

  local media_dropped = false

  if create_rkey then
    if not changes.name or changes.name == "" or not changes.applicationType or changes.applicationType == "" then
      return { status = "skipped", reason = "newGame contribution lacks name or applicationType" }
    end
    subject = "at://" .. pentaract.did .. "/" .. GAME_COLLECTION .. "/" .. create_rkey
    local game
    game, fields = effective_changes(changes, {})
    game["$type"] = GAME_COLLECTION
    game.createdAt = now()
    -- IGDB games have always been published on import.
    game.publishedAt = now()
    result.fields = fields
    result.created = true
    result.subject = subject

    if opts.dry_run then
      return result
    end

    -- The slug goes in first so the game's index hook can see it, and comes
    -- out again if the create fails.
    local slug, inserted = assign_slug(changes.name, subject)
    local function create()
      return pentaract:create_record({ collection = GAME_COLLECTION, rkey = create_rkey, record = game })
    end
    -- The full record is always tried first, even once the deferral cap has
    -- been reached: the blobs may have arrived since the last attempt.
    local ok, err = pcall(create)
    if not ok and is_missing_blob_error(err) and game.media ~= nil and give_up_media then
      game.media = nil
      fields = without_media(fields)
      result.fields = fields
      media_dropped = true
      ok, err = pcall(create)
    end
    if not ok then
      if inserted then
        db.raw("DELETE FROM slugs WHERE slug = $1 AND uri = $2", { slug, subject })
      end
      if is_missing_blob_error(err) and game.media ~= nil then
        record_deferral(contribution_uri, err)
        return { status = "deferred", reason = "media blobs are not in the catalogue repo", subject = subject }
      end
      error(err)
    end
  else
    if opts.dry_run then
      return result
    end

    local function put(fields_to_apply)
      -- Only top-level fields are replaced, so a shallow copy keeps
      -- current.record intact for a second attempt.
      local game = {}
      for k, v in pairs(current.record) do
        game[k] = v
      end
      for _, f in ipairs(fields_to_apply) do
        game[f] = diff[f]
      end
      game["$type"] = GAME_COLLECTION
      game.uri = nil
      game.cid = nil
      return pentaract:put_record({
        collection = GAME_COLLECTION,
        rkey = rkey_of(subject),
        record = game,
        swap_cid = current.cid,
      })
    end

    -- The full change is always tried first, even once the deferral cap has
    -- been reached: the blobs may have arrived since the last attempt.
    local to_apply = fields
    local ok, err = pcall(put, to_apply)
    if not ok and is_missing_blob_error(err) and contains(to_apply, "media") and give_up_media then
      to_apply = without_media(fields)
      media_dropped = true
      ok, err = true, nil
      if #to_apply > 0 then
        ok, err = pcall(put, to_apply)
      end
    end

    if not ok then
      if not (is_missing_blob_error(err) and contains(to_apply, "media")) then
        error(err)
      end
      -- The new media references blobs the catalogue PDS does not hold.
      -- Nothing is applied: a partial apply that stays pending would be
      -- re-applied by later sweeps over whatever changed since.
      record_deferral(contribution_uri, err)
      return { status = "deferred", reason = "media blobs are not in the catalogue repo", subject = subject, attempts = (deferral and deferral.attempts or 0) + 1 }
    end
    result.fields = to_apply
  end

  clear_deferral(contribution_uri)
  if media_dropped then
    result.mediaDropped = true
  end

  -- A verification credits the contributor for something that landed. A
  -- media-only change whose media was given up on applied nothing.
  -- (A rerun after a failure between the game write and the verification
  -- finds the game matching and lands in the no-op branch, so that
  -- contribution goes uncredited. It is rare, and crediting every no-op
  -- would be worse.)
  if #result.fields > 0 then
    verify(pentaract, ref, author, subject, c.contributionType, opts)
  end

  local reason = "Auto-accepted: contribution from an automated account."
  if media_dropped then
    reason = "Auto-accepted without media: media unavailable in catalogue repo."
  end
  write_review(pentaract, ref, author, "approved", reason)

  return result
end

-- Two jobs can pick up the same contribution (the one createContribution
-- queued and a sweep). When one fails, it may only be because the other got
-- there first: report that as a skip, not a failure.
local function process_guarded(contribution_uri, opts)
  local ok, res = pcall(process, contribution_uri, opts)
  if ok then
    return res
  end
  if not is_grant_error(res) and pentaract_has(REVIEW_COLLECTION, contribution_uri) then
    return { status = "skipped", reason = "reviewed by a concurrent job" }
  end
  error(res, 0)
end

local function resolve_writes(input)
  local writes = input.writes
  if writes == nil or writes == "" then
    writes = env.AUTO_ACCEPT_WRITES
  end
  if writes == nil or writes == "" then
    writes = "full"
  end
  if writes ~= "full" and writes ~= "minimal" then
    error("writes must be 'full' or 'minimal', got " .. tostring(writes))
  end
  return writes
end

-- Sweep cursors are "<createdAt>|<uri>", the sweep's sort key.
local function parse_cursor(after)
  if not after or after == "" then
    return "", ""
  end
  local created, uri = after:match("^(.-)|(.*)$")
  if not created then
    error("after must be a cursor a previous sweep reported")
  end
  return created, uri
end

-- Contributions a sweep can actually act on: no Pentaract review yet, and
-- either a complete newGame or a correction to a game that exists in the
-- Pentaract repo. Owner-held, non-game and vanished subjects, and newGames
-- missing a name or applicationType, are skipped by process() every time, so
-- leaving them in would let them fill every sweep's window. Deferrals that are
-- not due are left out too; they would only report "waiting".
local SWEEP_ACTIONABLE =
  "c.collection = 'games.gamesgamesgamesgames.contribution' " ..
  "AND c.did = ANY(string_to_array($1, ',')) " ..
  "AND NOT EXISTS (SELECT 1 FROM happyview_records r " ..
    "WHERE r.collection = 'games.gamesgamesgamesgames.contributionReview' " ..
    "AND r.did = $2 " ..
    "AND r.record::jsonb->'contribution'->>'uri' = c.uri) " ..
  "AND ((COALESCE(c.record::jsonb->>'subject', '') = '' " ..
      "AND COALESCE(c.record::jsonb->'changes'->>'name', '') <> '' " ..
      "AND COALESCE(c.record::jsonb->'changes'->>'applicationType', '') <> '') " ..
    "OR EXISTS (SELECT 1 FROM happyview_records g " ..
      "WHERE g.uri = c.record::jsonb->>'subject' AND g.did = $2 " ..
      "AND g.collection = 'games.gamesgamesgamesgames.game')) "

-- A deferral is due when its retry spacing has passed or either cap is reached.
local DEFERRAL_DUE =
  "(d.last_attempt_at <= now() - ($3 * interval '1 hour') " ..
  "OR d.attempts >= $4 " ..
  "OR d.first_deferred_at <= now() - ($5 * interval '1 day'))"

local function sweep_dids(input)
  local dids = auto_accept_did_list()
  if #dids == 0 then
    error("AUTO_ACCEPT_DIDS is not configured")
  end
  -- A sweep an auto-accept account queued for itself covers only its own
  -- contributions.
  if input.author and input.author ~= "" then
    if not AUTO_ACCEPT_DIDS[input.author] then
      error("author is not an auto-accept account: " .. input.author)
    end
    dids = { input.author }
  end
  return table.concat(dids, ",")
end

-- AUTO_ACCEPT_SWEEP_SINCE (or a chained job's `since`): sweeps skip
-- contributions whose createdAt is earlier. Unset means no cutoff. It is a
-- hold on the backlog, so sweeps don't process old contributions until
-- someone clears it; per-contribution jobs ignore it.
local function sweep_since(input)
  local since = input.since
  if since == nil or since == "" then
    since = env.AUTO_ACCEPT_SWEEP_SINCE
  end
  if since == nil or since == "" then
    return ""
  end
  if not tostring(since):match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d") then
    error("AUTO_ACCEPT_SWEEP_SINCE must be a datetime like 2026-11-14T00:00:00Z, got " .. tostring(since))
  end
  return since
end

local function sweep(input, opts)
  local limit = math.floor(tonumber(input.limit) or DEFAULT_SWEEP_LIMIT)
  if limit < 1 then
    limit = 1
  elseif limit > MAX_SWEEP_LIMIT then
    limit = MAX_SWEEP_LIMIT
  end

  local dids = sweep_dids(input)
  local max_attempts, max_days, retry_hours = media_limits()
  local after_created, after_uri = parse_cursor(input.after)
  local since = sweep_since(input)

  local counts = { applied = 0, noop = 0, superseded = 0, deferred = 0, waiting = 0, skipped = 0, failed = 0 }
  local failures = {}
  local processed = 0

  local function handle_row(uri)
    local ok, res = pcall(process_guarded, uri, opts)
    if not ok then
      if is_grant_error(res) then
        error("stopped at " .. uri .. ": " .. tostring(res))
      end
      counts.failed = counts.failed + 1
      if #failures < 50 then
        table.insert(failures, { uri = uri, error = tostring(res) })
      end
      job.warn("failed " .. uri .. ": " .. tostring(res))
    else
      counts[res.status] = (counts[res.status] or 0) + 1
    end
    processed = processed + 1
    if processed % 25 == 0 then
      job.progress({ processed = processed, counts = counts })
    end
  end

  -- 1. Deferrals that are due, oldest deferral first. The first job of a
  --    sweep chain does this; the jobs it chains to only continue the scan.
  if not input.continued then
    local due = db.raw(
      "SELECT c.uri FROM happyview_records c " ..
      "JOIN contribution_deferrals d ON d.uri = c.uri " ..
      "WHERE " .. SWEEP_ACTIONABLE .. "AND " .. DEFERRAL_DUE .. " " ..
      "AND COALESCE(c.record::jsonb->>'createdAt', '') >= $7 " ..
      "ORDER BY d.first_deferred_at LIMIT $6",
      { dids, env.PENTARACT_DID, retry_hours, max_attempts, max_days, limit, since }
    )
    for _, row in ipairs(due or {}) do
      if job.should_stop() then
        break
      end
      handle_row(row.uri)
    end
  end

  -- 2. Everything else that is actionable, oldest first, so that even without
  --    the supersede check an older change never lands last.
  local rows = db.raw(
    "SELECT c.uri, COALESCE(c.record::jsonb->>'createdAt', '') AS created FROM happyview_records c " ..
    "WHERE " .. SWEEP_ACTIONABLE ..
    "AND NOT EXISTS (SELECT 1 FROM contribution_deferrals d WHERE d.uri = c.uri AND NOT " .. DEFERRAL_DUE .. ") " ..
    "AND (COALESCE(c.record::jsonb->>'createdAt', ''), c.uri) > ($6, $7) " ..
    "AND COALESCE(c.record::jsonb->>'createdAt', '') >= $9 " ..
    "ORDER BY COALESCE(c.record::jsonb->>'createdAt', ''), c.uri LIMIT $8",
    { dids, env.PENTARACT_DID, retry_hours, max_attempts, max_days, after_created, after_uri, limit, since }
  )

  local last = input.after
  local stopped = false
  for _, row in ipairs(rows or {}) do
    if job.should_stop() then
      stopped = true
      break
    end
    handle_row(row.uri)
    last = (row.created or "") .. "|" .. row.uri
  end

  -- 3. A full window means there may be more: chain a job that continues
  --    after this one's cursor, so a sweep always drains. The cursor only
  --    moves forward, so the chain ends.
  local done = not rows or #rows < limit
  local next_job
  if not done and not stopped then
    next_job = jobs.create("contribution.auto-accept", {
      sweep = true,
      continued = true,
      author = input.author,
      limit = limit,
      after = last,
      writes = input.writes,
      dryRun = input.dryRun,
      -- The cutoff the chain started with, so changing the variable mid-chain
      -- does not change what one sweep covers.
      since = since ~= "" and since or nil,
    })
  end

  job.progress({ processed = processed, after = last, counts = counts, done = done, next = next_job })
  return { counts = counts, after = last, done = done, next = next_job, failures = toarray(failures) }
end

function handle()
  local input = job.input or {}
  local opts = {
    writes = resolve_writes(input),
    dry_run = input.dryRun == true,
  }

  -- Checked first, so a dead grant fails the job before anything is written.
  opts.pentaract = pentaract_repo()

  if input.sweep then
    local out = sweep(input, opts)
    log("contribution.auto-accept sweep: " .. json.encode(out.counts) .. " after=" .. tostring(out.after))
    return out
  end

  if not input.uri or input.uri == "" then
    error("uri is required unless sweep is set")
  end

  opts.cid = input.cid
  local res = process_guarded(input.uri, opts)
  log("contribution.auto-accept " .. input.uri .. ": " .. res.status .. (res.reason and (" (" .. res.reason .. ")") or ""))
  return res
end
