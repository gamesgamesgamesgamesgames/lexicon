// Rewrites of the codemod's output that are mechanical for this repo but
// not in general. Each one matches a pattern our scripts repeat and leaves
// anything else as the codemod wrote it, so a script that changes shape on
// `main` keeps its marker rather than getting a wrong rewrite.

/** The helper that looks up a linked repo's grant. */
const GRANT_HELPER = `
-- v3: \`linked_repos.get\` always returns a handle, and the handle carries no
-- fields. The grant from \`linked_repos.list()\` says whether the account is
-- linked, and its status.
local function __linked_repo_grant(did)
  for _, grant in ipairs(linked_repos.list()) do
    if grant.did == did then
      return grant
    end
  end
  return nil
end
`;

const HANDLE_MARKER = (name: string) =>
  new RegExp(`^[ \\t]*-- codemod: '${name}' is a handle and v3 handles are never nil[^\\n]*\\n`, "m");
const FIELDS_MARKER = /^[ \t]*-- codemod: a linked-repos handle carries no fields[^\n]*\n/;

/**
 * `local repo = linked_repos.get(did)` followed by `if not repo then`: v3
 * never returns nil, so the existence check (and any read of `repo.status`)
 * moves to the grant.
 */
export function linkedRepoGrants(source: string): string {
  const get = /^([ \t]*)local (\w+) = linked_repos\.get\(([^\n]+)\)\n/gm;
  let out = source;
  let changed = false;
  for (const match of [...source.matchAll(get)]) {
    const [line, indent, name, did] = match;
    const start = out.indexOf(line);
    if (start < 0) continue;
    const after = out.slice(start + line.length);
    const marker = after.match(HANDLE_MARKER(name));
    if (!marker || marker.index !== 0) continue;
    const rest = after.slice(marker[0].length);
    const check = rest.match(new RegExp(`^([ \\t]*)if not ${name} then\\n`));
    if (!check) continue;

    const grant = `${name}_grant`;
    let tail = rest.slice(check[0].length);
    // Within this function, a marked read of `<name>.status` reads the grant.
    const end = tail.search(/^end\b/m);
    let body = end < 0 ? tail : tail.slice(0, end);
    // Drop the marker above each line that reads `<name>.status`.
    body = body.replace(
      new RegExp(`${FIELDS_MARKER.source}(?=[^\\n]*\\b${name}\\.status\\b)`, "gm"),
      "",
    );
    body = body.replace(new RegExp(`\\b${name}\\.status\\b`, "g"), `${grant}.status`);
    tail = end < 0 ? body : body + tail.slice(end);

    out =
      out.slice(0, start) +
      `${line}${indent}local ${grant} = __linked_repo_grant(${did})\n` +
      `${check[1]}if not ${grant} then\n` +
      tail;
    changed = true;
  }
  if (!changed) return source;
  // After the require that binds `linked_repos`.
  const binding = /^local linked_repos = require\("happyview\.linked_repos"\)\n/m;
  const at = out.match(binding);
  if (!at || at.index === undefined) return source;
  const insertAt = at.index + at[0].length;
  return out.slice(0, insertAt) + GRANT_HELPER + out.slice(insertAt);
}

const BACKLINKS_HELPER = `
-- v2's db.backlinks(opts) over happyview.backlinks, for calls whose options
-- the codemod couldn't read. A nil option is skipped, as v2 ignored it, and
-- each row comes back as v2 returned it: the record body with \`uri\` on it.
local __v2_backlinks_lib = require("happyview.backlinks")
local function __v2_backlinks(opts)
  local page = __v2_backlinks_lib.to(opts.uri)
    :collection(opts.collection)
    :did(opts.did)
    :limit(opts.limit)
    :cursor(opts.cursor)
    :run()
  for index, row in ipairs(page.records) do
    local body = row.record
    body.uri = row.uri
    page.records[index] = body
  end
  return page
end
`;

const BACKLINKS_MARKED =
  /^[ \t]*-- codemod: db\.backlinks has options this rewrite cannot map[^\n]*\n([^\n]*)\bdb\.backlinks\(/gm;

/**
 * A marked \`db.backlinks(opts)\` whose options are a variable: it calls a
 * helper that maps v2's five options onto the v3 chain at run time.
 */
export function dynamicBacklinks(source: string): string {
  if (!BACKLINKS_MARKED.test(source)) return source;
  BACKLINKS_MARKED.lastIndex = 0;
  const out = source.replace(BACKLINKS_MARKED, (_m, before: string) => `${before}__v2_backlinks(`);
  return insertAfterRequires(out, BACKLINKS_HELPER);
}

/** `text` after the file's first run of top-level \`local x = require(...)\` lines. */
function insertAfterRequires(source: string, text: string): string {
  const lines = source.split("\n");
  const first = lines.findIndex((l) => /^local \w+ = require\(/.test(l));
  if (first < 0) return text.trimStart() + "\n" + source;
  let last = first;
  while (last + 1 < lines.length && /^local \w+ = require\(/.test(lines[last + 1])) last++;
  lines.splice(last + 1, 0, text.replace(/\n$/, ""));
  return lines.join("\n");
}

const ATPROTO_LABELS_MARKED =
  /^[ \t]*-- codemod: atproto has no mechanical equivalent[^\n]*\n(?=[^\n]*\batproto\.get_labels)/gm;

/**
 * v2's label lookups (\`atproto.get_labels\`, \`atproto.get_labels_batch\`)
 * keep their names and shapes in \`happyview.atproto\`, so binding the
 * library is the whole rewrite.
 */
export function atprotoLabels(source: string): string {
  if (!ATPROTO_LABELS_MARKED.test(source)) return source;
  ATPROTO_LABELS_MARKED.lastIndex = 0;
  const out = source.replace(ATPROTO_LABELS_MARKED, "");
  if (/^local atproto = require\("happyview\.atproto"\)$/m.test(out)) return out;
  return insertAfterRequires(out, 'local atproto = require("happyview.atproto")\n');
}

export function applyFixups(source: string): string {
  return atprotoLabels(dynamicBacklinks(linkedRepoGrants(source)));
}

/** HappyView's rule for a script's description: the first paragraph of its leading comment. */
export function leadingDescription(source: string): string | undefined {
  const lines: string[] = [];
  let text = source.replace(/^#![^\n]*\n/, "").replace(/^\s+/, "");
  const block = text.match(/^--\[(=*)\[/);
  if (block) {
    const close = `]${block[1]}]`;
    const body = text.slice(block[0].length);
    const endAt = body.indexOf(close);
    for (const l of (endAt < 0 ? body : body.slice(0, endAt)).split("\n")) {
      lines.push(l.trim().replace(/^\*+/, "").trim());
    }
  } else {
    for (const l of text.split("\n")) {
      const t = l.trimStart();
      if (!t.startsWith("--")) break;
      lines.push(t.slice(2).replace(/^[-/!]+/, "").trim());
    }
  }
  const paragraph: string[] = [];
  let started = false;
  for (const l of lines) {
    if (!l) {
      if (started) break;
      continue;
    }
    started = true;
    paragraph.push(l);
  }
  return paragraph.length ? paragraph.join(" ") : undefined;
}

export const MAX_DESCRIPTION = 300;

/** At most `MAX_DESCRIPTION` characters, cut at a sentence end where there is one. */
export function shortDescription(text: string): string {
  const chars = [...text];
  if (chars.length <= MAX_DESCRIPTION) return text;
  const head = chars.slice(0, MAX_DESCRIPTION).join("");
  const sentence = head.match(/^.*[.!?](?=\s|$)/s);
  if (sentence && sentence[0].length >= 40) return sentence[0];
  return `${chars.slice(0, MAX_DESCRIPTION - 1).join("").trimEnd()}…`;
}
