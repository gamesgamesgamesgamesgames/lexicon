// Convert this repo into a HappyView v3 project (HAP-708).
//
// The repo deploys to a HappyView 2.17 instance from `main`, and other work
// lands there all the time. So the v3 project isn't kept by hand on a
// long-lived branch: this script rebuilds it from whatever `main` holds,
// and the hand-written fixes live in `scripts/v3/patches/`, applied after.
//
//   bun scripts/v3/convert.ts [--out out/v3] [--codemod PATH]
//
// `--codemod` (or HAPPYVIEW_CODEMOD) is HappyView's `happyview-codemod`
// binary, built from gamesgamesgamesgamesgames/happyview:
//   cargo build --bin happyview-codemod
//
// What it does:
//   - copies every lexicon to `src/lexicons/`;
//   - moves each handler next to its lexicon, as v3's layout expects:
//     a query or procedure to `<nsid>.lua`, a record script to
//     `<nsid>.index.lua` (v2 deployed it as `record.index:<nsid>`);
//   - copies the jobs in `src/jobs/` as `job.run:<file name>`;
//   - runs each handler through the codemod, which rewrites it onto v3's
//     `handle(input, ctx)` contract and its libraries;
//   - writes `happyview.toml`, naming the libraries the handlers require;
//   - applies `scripts/v3/patches/*.patch` in name order;
//   - writes `CONVERSION.md`: every codemod note, and the files still marked.

import { spawnSync } from "node:child_process";
import {
  copyFileSync,
  existsSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { dirname, join, relative, resolve } from "node:path";
import { jobsTableReads, splitSql, type SqlCall } from "./sql.ts";
import { applyFixups, leadingDescription, MAX_DESCRIPTION, shortDescription } from "./fixups.ts";

const ROOT = resolve(import.meta.dir, "../..");

// The official plugin publisher (HappyProto's registry account).
const OFFICIAL = "did:plc:mo7vq4jbioxwafy5zkcc3eux";
const CHANNEL = "beta";

type Kind = "query" | "procedure" | "record" | "job";

interface Converted {
  source: string;
  target: string;
  kind: Kind;
  /** The trigger id HappyView gives the handler. */
  trigger: string;
  /** Set in happyview.toml when the leading comment is too long to be one. */
  description?: string;
  notes: string[];
  markers: number;
  sql: SqlCall[];
}

function args(): { out: string; codemod: string } {
  const argv = process.argv.slice(2);
  const value = (flag: string) => {
    const i = argv.indexOf(flag);
    return i >= 0 ? argv[i + 1] : undefined;
  };
  const codemod = value("--codemod") ?? process.env.HAPPYVIEW_CODEMOD;
  if (!codemod) {
    console.error("give --codemod PATH or HAPPYVIEW_CODEMOD (the happyview-codemod binary)");
    process.exit(2);
  }
  return { out: resolve(ROOT, value("--out") ?? "out/v3"), codemod };
}

function walk(dir: string, ext: string): string[] {
  if (!existsSync(dir)) return [];
  const found: string[] = [];
  for (const name of readdirSync(dir).sort()) {
    const path = join(dir, name);
    if (statSync(path).isDirectory()) found.push(...walk(path, ext));
    else if (name.endsWith(ext)) found.push(path);
  }
  return found;
}

function write(path: string, text: string) {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, text);
}

/** The `defs.main.type` of a lexicon file. */
function lexiconType(path: string): string | undefined {
  const doc = JSON.parse(readFileSync(path, "utf8"));
  return doc?.defs?.main?.type;
}

function nsidOf(lexiconPath: string): string {
  return relative(join(ROOT, "src/lexicons"), lexiconPath).replace(/\.json$/, "").split("/").join(".");
}

function runCodemod(codemod: string, file: string, kind: Kind, collection?: string) {
  const argv = ["--file", file, "--kind", kind];
  if (collection) argv.push("--collection", collection);
  const run = spawnSync(codemod, argv, { encoding: "utf8", maxBuffer: 64 * 1024 * 1024 });
  if (run.error) throw run.error;
  if (run.status !== 0 && !run.stdout) {
    throw new Error(`codemod failed on ${relative(ROOT, file)}: ${run.stderr}`);
  }
  const notes = run.stderr
    .split("\n")
    .map((line) => line.trim())
    .filter(Boolean);
  const { text, calls } = splitSql(jobsTableReads(applyFixups(run.stdout)));
  const markers = (text.match(/-- codemod:/g) ?? []).length;
  return { text, notes, markers, sql: calls };
}

function main() {
  const { out, codemod } = args();
  rmSync(out, { recursive: true, force: true });
  const converted: Converted[] = [];

  // Lexicons, and the handlers that sit beside them.
  for (const lexicon of walk(join(ROOT, "src/lexicons"), ".json")) {
    const rel = relative(ROOT, lexicon);
    copyFileSync(lexicon, mkdirAndReturn(join(out, rel)));

    const script = join(ROOT, "src/scripts", relative(join(ROOT, "src/lexicons"), lexicon)).replace(
      /\.json$/,
      ".lua",
    );
    if (!existsSync(script)) continue;
    const type = lexiconType(lexicon);
    const nsid = nsidOf(lexicon);
    let kind: Kind;
    let target: string;
    if (type === "query" || type === "procedure") {
      kind = type;
      target = rel.replace(/\.json$/, ".lua");
    } else if (type === "record") {
      kind = "record";
      target = rel.replace(/\.json$/, ".index.lua");
    } else {
      throw new Error(`${relative(ROOT, script)}: its lexicon is a ${type}, which takes no handler`);
    }
    const result = runCodemod(codemod, script, kind, nsid);
    write(join(out, target), result.text);
    const trigger = kind === "record" ? `record.index:${nsid}` : `xrpc.${kind}:${nsid}`;
    converted.push({
      source: relative(ROOT, script),
      target,
      kind,
      trigger,
      description: descriptionFor(result.text, lexiconDescription(lexicon)),
      notes: result.notes,
      markers: result.markers,
      sql: result.sql,
    });
  }

  // Jobs keep their file names, which are their job types.
  for (const job of walk(join(ROOT, "src/jobs"), ".lua")) {
    const target = relative(ROOT, job);
    const result = runCodemod(codemod, job, "job");
    write(join(out, target), result.text);
    const type = relative(join(ROOT, "src/jobs"), job).replace(/\.lua$/, "").split("/").join(".");
    converted.push({
      source: target,
      target,
      kind: "job",
      trigger: `job.run:${type}`,
      description: descriptionFor(result.text, undefined),
      notes: result.notes,
      markers: result.markers,
      sql: result.sql,
    });
  }

  // Scripts with no lexicon or job home would be silently dropped.
  const placed = new Set(converted.map((c) => c.source));
  const stray = walk(join(ROOT, "src/scripts"), ".lua")
    .map((p) => relative(ROOT, p))
    .filter((p) => !placed.has(p));
  if (stray.length) throw new Error(`scripts with no lexicon: ${stray.join(", ")}`);

  write(join(out, "happyview.toml"), toml(converted, out));
  write(join(out, ".gitignore"), ".happyview/\n.env\n");
  const failed = applyPatches(out);
  // Report SQL and markers as the patches leave them.
  for (const c of converted) {
    const text = readFileSync(join(out, c.target), "utf8");
    c.sql = splitSql(text).calls;
    c.markers = (text.match(/-- codemod:/g) ?? []).length;
  }
  write(join(out, "CONVERSION.md"), report(converted, failed));

  const markers = converted.reduce((n, c) => n + c.markers, 0);
  console.log(
    `converted ${converted.length} handlers into ${relative(ROOT, out)}: ` +
      `${markers} codemod markers left, ${failed.length} patches failed. See CONVERSION.md.`,
  );
  if (failed.length) process.exit(1);
}

function lexiconDescription(path: string): string | undefined {
  const text = JSON.parse(readFileSync(path, "utf8"))?.defs?.main?.description;
  return typeof text === "string" && text.trim() ? text.trim() : undefined;
}

/**
 * HappyView takes a script's description from its leading comment and
 * refuses one over 300 characters. Where ours runs longer, happyview.toml
 * names one instead: the lexicon's description when it fits, or the
 * comment's first sentence.
 */
function descriptionFor(source: string, fromLexicon: string | undefined): string | undefined {
  const leading = leadingDescription(source);
  if (!leading || [...leading].length <= MAX_DESCRIPTION) return undefined;
  if (fromLexicon && [...fromLexicon].length <= MAX_DESCRIPTION) return fromLexicon;
  return shortDescription(fromLexicon ?? leading);
}

function mkdirAndReturn(path: string): string {
  mkdirSync(dirname(path), { recursive: true });
  return path;
}

/** The `happyview.*` libraries the converted handlers require. */
function librariesUsed(out: string): string[] {
  const used = new Set<string>();
  for (const file of walk(join(out, "src"), ".lua")) {
    for (const m of readFileSync(file, "utf8").matchAll(/require\(\s*["'](happyview\.[a-z_-]+)["']\s*\)/g)) {
      used.add(m[1]);
    }
  }
  return [...used].sort();
}

function toml(converted: Converted[], out: string): string {
  const entry = (name: string) => `{ did = "${OFFICIAL}", name = "${name}", channel = "${CHANNEL}" }`;
  const libraries = librariesUsed(out).map(
    (lib) => `"${lib}" = ${entry(lib.replace(".", "-").replaceAll("_", "-"))}`,
  );
  const scripts = converted
    .filter((c) => c.description)
    .flatMap((c) => ["", `[scripts.${JSON.stringify(c.trigger)}]`, `description = ${JSON.stringify(c.description)}`]);
  return [
    "# Generated by scripts/v3/convert.ts from the v2 layout. Don't edit by hand:",
    "# change the v2 source or scripts/v3/patches/, and run the script again.",
    "",
    "[happyview]",
    'version = "3.0.0-beta.42"',
    "",
    "[instance]",
    'app_name = "Cartridge"',
    "",
    "[interpreters]",
    `lua = ${entry("happyview-lua")}`,
    "",
    "[libraries]",
    ...libraries,
    ...scripts,
    "",
  ].join("\n");
}

/** Apply `scripts/v3/patches/*.patch` to `out`, in name order. Returns the ones that failed. */
function applyPatches(out: string): string[] {
  const dir = join(ROOT, "scripts/v3/patches");
  if (!existsSync(dir)) return [];
  const failed: string[] = [];
  for (const name of readdirSync(dir).filter((n) => n.endsWith(".patch")).sort()) {
    // `patch`, not `git apply`: out/ sits inside this repo, where git apply
    // skips paths outside the current directory without saying so.
    const run = spawnSync("patch", ["-p1", "--forward", "--batch", "--silent", "-i", join(dir, name)], {
      cwd: out,
      encoding: "utf8",
    });
    if (run.status !== 0) {
      console.error(`patch ${name} failed:\n${run.stderr}`);
      failed.push(name);
    }
  }
  return failed;
}

function report(converted: Converted[], failedPatches: string[]): string {
  const lines = [
    "# v3 conversion report",
    "",
    "Generated by `scripts/v3/convert.ts`. A marker is a `-- codemod:` comment where the codemod",
    "found no mechanical rewrite; each needs a hand fix in `scripts/v3/patches/`.",
    "",
    `- Handlers: ${converted.length}`,
    `- Markers left: ${converted.reduce((n, c) => n + c.markers, 0)}, in ${converted.filter((c) => c.markers).length} files`,
    `- Patches that failed to apply: ${failedPatches.length ? failedPatches.join(", ") : "none"}`,
  ];
  const sides = new Map<string, number>();
  for (const c of converted) for (const q of c.sql) sides.set(q.side, (sides.get(q.side) ?? 0) + 1);
  const attention = converted.flatMap((c) =>
    c.sql
      .filter((q) => q.side !== "store" && (q.side !== "local" || q.notes.length))
      .map((q) => `| \`${c.target}:${q.line}\` | ${q.side}${q.via ? ` (via \`${q.via}\`)` : ""} | ${q.notes.join("; ")} |`),
  );
  const sqlSection = [
    "",
    "## SQL",
    "",
    "A read of the record views alone runs on the network store (Postgres) and keeps its SQL. Everything",
    "else runs on the tenant's SQLite and is rewritten for it. HappyView refuses a read that mixes the two",
    "(`mixed`) and any other `happyview_*` table (`refused`). `unknown` is SQL this pass couldn't see.",
    "",
    ...[...sides].sort().map(([side, n]) => `- ${side}: ${n}`),
    "",
    "| Call | Runs | Still to do |",
    "| --- | --- | --- |",
    ...attention,
    "",
    "## Codemod notes",
    "",
    "| Handler | Kind | Markers | Notes |",
    "| --- | --- | --- | --- |",
  ];
  lines.push(...sqlSection);
  for (const c of converted) {
    if (!c.markers && !c.notes.length) continue;
    const notes = c.notes.map((n) => n.replace(/\|/g, "\\|")).join("<br>");
    lines.push(`| \`${c.target}\` | ${c.kind} | ${c.markers} | ${notes} |`);
  }
  return `${lines.join("\n")}\n`;
}

main();
