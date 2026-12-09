// Where each `sql.raw(...)` runs on a HappyProto tenant, and the SQLite
// rewrite of the ones that run locally.
//
// A read that touches only the record views (`happyview_records`,
// `happyview_record_refs`, `happyview_records_by_collection`) runs on the
// network store, which is Postgres, so it keeps its Postgres SQL. Everything
// else (the operator tables, and writes) runs on the tenant's own SQLite.
// HappyView refuses a read that mixes the two, and the protected
// `happyview_*` tables (spaces among them); those are reported, not rewritten.

const RECORD_VIEW = /\bhappyview_(?:records_by_collection|record_refs|records)\b/i;
const OTHER_HAPPYVIEW = /\bhappyview_(?!records_by_collection\b|record_refs\b|records\b|labels\b|jobs\b|lexicons\b)[a-z_]+/i;
const TABLE = /\b(?:FROM|JOIN|INTO|UPDATE|TABLE(?:\s+IF\s+NOT\s+EXISTS)?)\s+([a-z_][a-z0-9_]*)(?![a-z0-9_]|\s*\()/gi; // a name, not a function

export type SqlSide = "store" | "local" | "mixed" | "refused" | "unknown";

export interface SqlCall {
  line: number;
  side: SqlSide;
  /** Set when the SQL is built from a variable this pass resolved. */
  via?: string;
  notes: string[];
}

interface Literal {
  start: number; // index of the opening quote or bracket
  end: number; // index after the closing quote or bracket
  open: string;
  close: string;
  body: string;
}

/** Index after the `)` matching the `(` at `open`, skipping strings and comments. */
export function matchParen(src: string, open: number): number {
  let depth = 0;
  for (let i = open; i < src.length; i++) {
    const c = src[i];
    if (c === '"' || c === "'") {
      i = skipQuoted(src, i) - 1;
    } else if (src.startsWith("--", i)) {
      const nl = src.indexOf("\n", i);
      i = nl < 0 ? src.length : nl;
    } else if (/^\[=*\[/.test(src.slice(i, i + 8))) {
      i = skipLong(src, i) - 1;
    } else if (c === "(") depth++;
    else if (c === ")") {
      depth--;
      if (depth === 0) return i + 1;
    }
  }
  return src.length;
}

function skipQuoted(src: string, i: number): number {
  const q = src[i];
  for (let j = i + 1; j < src.length; j++) {
    if (src[j] === "\\") j++;
    else if (src[j] === q) return j + 1;
  }
  return src.length;
}

function skipLong(src: string, i: number): number {
  const m = src.slice(i).match(/^\[(=*)\[/)!;
  const close = `]${m[1]}]`;
  const end = src.indexOf(close, i + m[0].length);
  return end < 0 ? src.length : end + close.length;
}

/** The string literals in `src[from, to)`, outside comments. */
export function literals(src: string, from: number, to: number): Literal[] {
  const out: Literal[] = [];
  for (let i = from; i < to; i++) {
    const c = src[i];
    if (src.startsWith("--", i)) {
      const nl = src.indexOf("\n", i);
      i = nl < 0 ? to : nl;
    } else if (c === '"' || c === "'") {
      const end = skipQuoted(src, i);
      out.push({ start: i, end, open: c, close: c, body: src.slice(i + 1, end - 1) });
      i = end - 1;
    } else if (/^\[=*\[/.test(src.slice(i, i + 8))) {
      const m = src.slice(i).match(/^\[(=*)\[/)!;
      const end = skipLong(src, i);
      const close = `]${m[1]}]`;
      out.push({ start: i, end, open: m[0], close, body: src.slice(i + m[0].length, end - close.length) });
      i = end - 1;
    }
  }
  return out;
}

function sideOf(sql: string): SqlSide {
  if (!sql.trim()) return "unknown";
  const records = RECORD_VIEW.test(sql);
  if (OTHER_HAPPYVIEW.test(sql)) return "refused";
  const tables = [...sql.matchAll(TABLE)].map((m) => m[1]).filter((t) => !RECORD_VIEW.test(t));
  const write = /^\s*(insert|update|delete|create|drop|alter|replace)\b/i.test(sql);
  // A write runs locally, where the record views hold none of the store's records.
  if (records && write) return "mixed";
  if (records && tables.length) return "mixed";
  if (records) return "store";
  return tables.length || write ? "local" : "unknown";
}

/** Postgres SQL as SQLite reads it, for the constructs our operator-table SQL uses. */
export function toSqlite(sql: string, notes: string[]): string {
  let out = sql;
  // Numbered rather than bare `?`: a Postgres parameter used twice stays one
  // parameter, and the order the binds come in doesn't change.
  out = out.replace(/\$(\d+)/g, "?$1");
  out = out.replace(/\bNOW\(\)\s*([+-])\s*INTERVAL\s*'([^']+)'/gi, (_m, sign, span) => `datetime('now', '${sign}${span}')`);
  out = out.replace(/\bNOW\(\)/gi, "datetime('now')");
  // Seconds since a timestamp, as Postgres EXTRACT(EPOCH ...) gives them.
  out = out.replace(
    /\(EXTRACT\(EPOCH FROM \(datetime\('now'\) - (\w+)\)\) \/ (\d+)\)::float8/gi,
    (_m, col, unit) => `((julianday('now') - julianday(${col})) * 86400.0 / ${unit})`,
  );
  out = out.replace(/\bILIKE\b/gi, "LIKE");
  out = out.replace(/::jsonb?\b/gi, "");
  out = out.replace(/\b(\w+)::(?:int|integer|bigint|int8|int4)\b/gi, "CAST($1 AS INTEGER)");
  out = out.replace(/\b(\w+)::(?:float8|float|double precision|numeric|real)\b/gi, "CAST($1 AS REAL)");
  out = out.replace(/\b(\w+)::text\b/gi, "CAST($1 AS TEXT)");
  out = out.replace(/\bTIMESTAMPTZ\b/gi, "TEXT").replace(/\bJSONB\b/gi, "TEXT");
  out = out.replace(/\bBIGSERIAL\s+PRIMARY\s+KEY\b/gi, "INTEGER PRIMARY KEY AUTOINCREMENT");
  out = out.replace(/\bSERIAL\s+PRIMARY\s+KEY\b/gi, "INTEGER PRIMARY KEY AUTOINCREMENT");
  for (const [rx, what] of [
    [/::\s*[a-z_]+/i, "a cast"],
    [/\bEXTRACT\s*\(/i, "EXTRACT"],
    [/\bjsonb_\w+\s*\(|\bjson_(?:build_\w+|agg|array_elements\w*|object_agg)\s*\(/i, "a Postgres JSON function"],
    [/\b(ANY|ALL)\s*\(/i, "ANY/ALL"],
    [/\bpg_[a-z_]+/i, "the Postgres catalogue"],
    [/\bDO\s+\$\$/i, "a DO block"],
  ] as const) {
    if (rx.test(out)) notes.push(`still uses ${what}`);
  }
  return out;
}

/** The literals of every statement before `before` that assigns or appends to `name`. */
function assigned(source: string, name: string, before: number): Literal[] {
  const out: Literal[] = [];
  const assign = new RegExp(`(?:^|[^.\\w])(?:local\\s+)?${name}\\s*=(?!=)`, "g");
  for (const a of source.slice(0, before).matchAll(assign)) {
    const from = a.index! + a[0].length;
    // To the end of the statement: the next line that doesn't continue it.
    let to = from;
    let d = 0;
    for (let i = from; i < before; i++) {
      const c = source[i];
      if (c === '"' || c === "'") i = skipQuoted(source, i) - 1;
      else if (/^\[=*\[/.test(source.slice(i, i + 8))) i = skipLong(source, i) - 1;
      else if (c === "(" || c === "{") d++;
      else if (c === ")" || c === "}") d--;
      else if (c === "\n" && d <= 0) {
        const next = source.slice(i + 1).match(/^\s*(\.\.|"|'|\[\[)/);
        const prev = source.slice(from, i).trimEnd();
        if (!next && !prev.endsWith("..")) {
          to = i;
          break;
        }
      }
      to = i + 1;
    }
    out.push(...literals(source, from, to));
  }
  return out;
}

/** The text of the file-scope string constants (`UPPER_CASE`) that `literals` concatenate. */
function constantsIn(source: string, from: number, to: number, before: number, seen = new Set<string>()): string {
  const code = source.slice(from, to).replace(/"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|\[\[[\s\S]*?\]\]/g, "");
  const parts: string[] = [];
  for (const [name] of code.matchAll(/\b[A-Z][A-Z0-9_]{2,}\b/g)) {
    if (seen.has(name)) continue;
    seen.add(name);
    const lits = assigned(source, name, before);
    parts.push(...lits.map((l) => l.body));
    for (const l of lits) parts.push(constantsIn(source, l.start, l.end, before, seen));
  }
  return parts.join(" ");
}

/**
 * Rewrite the local SQL in `source` for SQLite, and say where every call runs.
 */
export function splitSql(source: string): { text: string; calls: SqlCall[] } {
  const calls: SqlCall[] = [];
  const edits: { start: number; end: number; text: string }[] = [];
  const lineOf = (i: number) => source.slice(0, i).split("\n").length;
  const rewrite = (lits: Literal[], notes: string[]) => {
    for (const lit of lits) {
      const body = toSqlite(lit.body, notes);
      if (body !== lit.body) edits.push({ start: lit.start, end: lit.end, text: lit.open + body + lit.close });
    }
  };
  const done = new Set<number>();

  for (const m of source.matchAll(/\bsql\.raw\s*\(/g)) {
    const open = m.index! + m[0].length - 1;
    const close = matchParen(source, open);
    // The first argument: up to the first top-level comma.
    let depth = 0;
    let argEnd = close - 1;
    for (let i = open + 1; i < close - 1; i++) {
      const c = source[i];
      if (c === '"' || c === "'") i = skipQuoted(source, i) - 1;
      else if (/^\[=*\[/.test(source.slice(i, i + 8))) i = skipLong(source, i) - 1;
      else if (source.startsWith("--", i)) i = source.indexOf("\n", i);
      else if (c === "(" || c === "{") depth++;
      else if (c === ")" || c === "}") depth--;
      else if (c === "," && depth === 0) {
        argEnd = i;
        break;
      }
    }
    const arg = source.slice(open + 1, argEnd);
    let lits = literals(source, open + 1, argEnd);
    let via: string | undefined;
    const ident = arg.trim().match(/^([A-Za-z_]\w*)\b/);
    if (ident && !/^(true|false|nil)$/.test(ident[1])) {
      // A variable: every string assigned or appended to it earlier in the file.
      via = ident[1];
      const name = via;
      lits = assigned(source, name, m.index!);
    }
    // Constants spliced into the SQL count for where it runs, but aren't
    // rewritten here: other calls may share them.
    const spliced = via ? "" : constantsIn(source, open + 1, argEnd, m.index!);
    const sql = `${lits.map((l) => l.body).join(" ")} ${spliced}`;
    let side = sideOf(sql);
    const notes: string[] = [];
    if (side === "unknown" && !RECORD_VIEW.test(source)) {
      // Built at run time in a file that never names a record view.
      side = "local";
      notes.push("built at run time; placeholders are `$N` in order, which SQLite binds the same");
    }
    if (side === "local" && spliced.trim()) {
      const left: string[] = [];
      toSqlite(spliced, left);
      if (toSqlite(spliced, []) !== spliced || left.length) notes.push("splices in a constant that still has Postgres SQL");
    }
    if (side === "local") {
      const fresh = lits.filter((l) => !done.has(l.start));
      for (const l of fresh) done.add(l.start);
      rewrite(fresh, notes);
    }
    calls.push({ line: lineOf(m.index!), side, via, notes });
  }

  edits.sort((a, b) => b.start - a.start);
  let text = source;
  for (const e of edits) text = text.slice(0, e.start) + e.text + text.slice(e.end);
  return { text, calls };
}

// v2 scripts read `happyview_jobs` with Postgres SQL, JSON operators included.
// v3 has `happyview.jobs` for this (its `list_any` needs `jobs:read_any`, which
// the library declares), so these reads move to it. Two shapes appear in Cartridge:
// "is a job of this type already pending or running" and "read the caller's
// own job by id". Anything else is left for the report.

const OPEN_JOBS_HELPER = `
-- v3 reads jobs through happyview.jobs, not SQL. Rows keep the v2 shape.
local function __v2_open_jobs(job_type, keep)
  local open = jobs.list_any({ status = { "pending", "running" }, job_type = job_type, limit = 200 })
  -- list_any is newest first; v2 took the oldest.
  for i = #open, 1, -1 do
    local job = open[i]
    if not keep or keep(job) then
      return { { id = job.id, status = job.status, started_at = job.started_at } }
    end
  end
  return {}
end
`;

const OWN_JOB_HELPER = `
-- v3 reads jobs through happyview.jobs, not SQL. Rows keep the v2 shape,
-- with input, progress and result as JSON text.
local function __v2_own_job(id)
  local job = jobs.get(id)
  if not job then
    return {}
  end
  local function text(value)
    if value == nil then
      return nil
    end
    return json.encode(value)
  end
  return { {
    id = job.id,
    status = job.status,
    input = text(job.input),
    progress = text(job.progress),
    result = text(job.result),
    error = job.error,
  } }
end
`;

function ensureRequire(source: string, name: string, path: string): string {
  if (new RegExp(`^local\\s+${name}\\s*=\\s*require\\(`, "m").test(source)) return source;
  const requires = [...source.matchAll(/^local\s+\w+\s*=\s*require\([^)]*\)[ \t]*$/gm)];
  const line = `local ${name} = require("${path}")\n`;
  if (!requires.length) return line + source;
  const last = requires[requires.length - 1];
  const at = last.index! + last[0].length + 1;
  return source.slice(0, at) + line + source.slice(at);
}

function insertAfterRequires(source: string, text: string): string {
  const requires = [...source.matchAll(/^local\s+\w+\s*=\s*require\([^)]*\)[ \t]*$/gm)];
  const last = requires[requires.length - 1];
  const at = last.index! + last[0].length + 1;
  return source.slice(0, at) + text + (source[at] === "\n" ? "" : "\n") + source.slice(at);
}

export function jobsTableReads(source: string): string {
  if (!/\bhappyview_jobs\b/.test(source)) return source;
  const edits: { start: number; end: number; text: string }[] = [];
  let open = false;
  let own = false;
  for (const m of source.matchAll(/\bsql\.raw\s*\(/g)) {
    const end = matchParen(source, m.index! + m[0].length - 1);
    const call = source.slice(m.index!, end);
    const sql = literals(source, m.index!, end)
      .map((l) => l.body)
      .join("")
      .replace(/\s+/g, " ");
    if (!/\bFROM happyview_jobs\b/i.test(sql)) continue;
    const params = call.match(/\{([^{}]*)\}\s*\)$/)?.[1].trim() ?? "";
    const pending = sql.match(
      /^SELECT [\w, ]+ FROM happyview_jobs WHERE job_type = '([\w.-]+)' AND status IN \('pending', 'running'\) (.*?)ORDER BY created_at LIMIT 1$/i,
    );
    if (pending && !pending[2]) {
      edits.push({ start: m.index!, end, text: `__v2_open_jobs("${pending[1]}")` });
      open = true;
    } else if (
      pending &&
      /^AND input::jsonb->>'sweep' = 'true' AND COALESCE\(input::jsonb->>'author', ''\) = \$1 $/.test(pending[2]) &&
      /^\w+$/.test(params)
    ) {
      const keep = `function(job) local i = job.input or {}; return i.sweep == true and (i.author or "") == ${params} end`;
      edits.push({ start: m.index!, end, text: `__v2_open_jobs("${pending[1]}", ${keep})` });
      open = true;
    } else if (
      /^SELECT [\w, ]+ FROM happyview_jobs WHERE id = \$1 AND created_by = \$2 LIMIT 1$/i.test(sql) &&
      /^[\w.]+\s*,\s*ctx\.caller_did$/.test(params)
    ) {
      // jobs.get answers only for the caller's own jobs, which is the v2 created_by check.
      edits.push({ start: m.index!, end, text: `__v2_own_job(${params.split(",")[0].trim()})` });
      own = true;
    }
  }
  edits.sort((a, b) => b.start - a.start);
  let text = source;
  for (const e of edits) text = text.slice(0, e.start) + e.text + text.slice(e.end);
  text = ensureRequire(text, "jobs", "happyview.jobs");
  if (own) text = ensureRequire(text, "json", "internal.json");
  if (open) text = insertAfterRequires(text, OPEN_JOBS_HELPER);
  if (own) text = insertAfterRequires(text, OWN_JOB_HELPER);
  return text;
}
