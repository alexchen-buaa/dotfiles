/**
 * Per-command working-tree diff for the built-in `bash` tool.
 *
 * The bash tool reports no file changes, so `sed -i`, `python - <<EOF`, `cp`,
 * `mv`, `rm` and generated files are invisible in the transcript. This
 * extension snapshots the git work tree before each bash call and diffs it
 * after, then renders the patch inside the bash tool box — the bash
 * equivalent of the diff the `edit`/`write` tools already show.
 *
 * Snapshotting reuses git instead of copying files: a throwaway GIT_DIR under
 * the tmpdir borrows the real repository's objects via
 * `objects/info/alternates`, so `git add -A` only writes objects that do not
 * already exist and unchanged files cost nothing (index stat cache). This is
 * how Claude Code computes its per-command `bashEditDiff`, which this
 * extension ports to pi.
 *
 * Guarantees:
 * - The patch lives in the tool result's `details` (exactly where the edit
 *   tool keeps its patch): persisted with the session, rendered by this
 *   extension, and never sent to the model — providers only read `content`.
 * - No tool, system prompt, or context is touched; the diff cannot change
 *   what the model sees or wake the agent.
 * - The repository is never modified: no index writes, no commits, no refs.
 *   Work tree-moving commands (checkout/stash/reset/...) are skipped, matching
 *   Claude Code's heuristic.
 * - Ignored files stay out (node_modules, caches), like `git add -A`.
 * - Files targeted by `edit`/`write` calls running in parallel with the bash
 *   call stay out too: those tools already show their own diff.
 * - Outside any repository, repositories nested a few levels below cwd are
 *   snapshotted instead (pi runs every bash call at cwd, so a `cd nested`
 *   inside the command would otherwise go unseen).
 */

import { mkdirSync, readFileSync, readdirSync, realpathSync, rmSync, statSync, writeFileSync } from "node:fs";
import { readdir } from "node:fs/promises";
import { basename, dirname, isAbsolute, join, relative, resolve } from "node:path";
import { homedir, tmpdir } from "node:os";
import {
  getAgentDir,
  renderDiff,
  type ExtensionAPI,
  type KeybindingHints,
  type Theme,
} from "@earendil-works/pi-coding-agent";
import { Box, Text } from "@earendil-works/pi-tui";

/**
 * Runtime config, re-read when the file's mtime changes:
 *   { "perFileLines": 0, "maxFiles": 5 }
 *
 * `perFileLines` caps the hunk lines shown per file in the folded view;
 * 0 keeps diffs hidden until ctrl+o (app.tools.expand). Expanding always
 * shows every stored line, regardless of this value.
 *
 * `maxFiles` caps how many files get hunks; the rest are counted.
 */
interface Config {
  perFileLines: number;
  maxFiles: number;
}

const CONFIG_PATH = join(getAgentDir(), "bash-edit-diff.json");
const DEFAULT_CONFIG: Config = { perFileLines: 0, maxFiles: 5 };
let configCache: { mtimeMs: number; value: Config } | undefined;

const intAtLeast = (v: unknown, min: number, fallback: number) =>
  typeof v === "number" && v >= min ? Math.floor(v) : fallback;

function config(): Config {
  try {
    const { mtimeMs } = statSync(CONFIG_PATH);
    if (configCache?.mtimeMs !== mtimeMs) {
      const raw = JSON.parse(readFileSync(CONFIG_PATH, "utf-8"));
      configCache = {
        mtimeMs,
        value: {
          perFileLines: intAtLeast(raw.perFileLines, 0, DEFAULT_CONFIG.perFileLines),
          maxFiles: intAtLeast(raw.maxFiles, 1, DEFAULT_CONFIG.maxFiles),
        },
      };
    }
    return configCache.value;
  } catch {
    return DEFAULT_CONFIG;
  }
}

/** Left gutter: connector, then two spaces of indent for hunk lines. */
const CONNECTOR = "└";
const INDENT = 2;
/** `git diff-tree -p` output cap; a larger patch falls back to a file list. */
const MAX_PATCH_BYTES = 4 * 1024 * 1024;
const GIT_TIMEOUT_MS = 30_000;
const DIR_PREFIX = "pi-bash-edit-diff-";

/** Nested-repo scan, used only when cwd is outside any repository. */
const NESTED_DEPTH = 3;
const NESTED_MAX_DIRS = 400;
const NESTED_MAX_REPOS = 8;
const NESTED_TTL_MS = 60_000;
const SKIP_DIRS = new Set([".git", "node_modules", ".venv", "venv", "target", "__pycache__", ".cache", ".Trash"]);

/**
 * Commands that move the work tree themselves. A before/after diff would
 * describe the checkout, merge or reset rather than the command's edits, so
 * these are skipped entirely (same list Claude Code uses).
 */
const TREE_MOVING =
  /^[ \t]*(?:sudo[ \t]+)?git[ \t]+(?:checkout|switch|stash|pull|merge|rebase|reset|restore|clean|cherry-pick|revert)\b/m;

interface DiffData {
  files: FileDiff[];
  /** Files over `maxFiles`, shown as "N more files". */
  moreFiles: number;
  /** Another bash call ran in the same repo during this command. */
  shared: boolean;
  /** Command looked like it moved the work tree, so nothing was diffed. */
  skipped: boolean;
  /** Patch exceeded MAX_PATCH_BYTES: files carry counts but no hunks. */
  pathsOnly?: boolean;
  /** Changed files left out because a parallel edit/write call targeted them. */
  omitted?: number;
}

interface Repo {
  /** Work tree root. */
  root: string;
  /** `root` with symlinks resolved, for matching edit/write paths. */
  realRoot: string;
  /** Throwaway GIT_DIR + index + borrowed objects. */
  privateDir: string;
}

interface Target {
  repo: Repo;
  /** Path of the repo relative to cwd, prepended to file paths; "" for cwd's own repo. */
  prefix: string;
  before?: string | null;
}

interface CallState {
  targets: Target[];
  /** Captured at tool_call: tool_execution_end carries no args. */
  treeMoving: boolean;
  /** True once this call incremented inFlight, so the decrement is symmetric. */
  counted: boolean;
  /**
   * Real paths of edit/write calls that overlapped this call. pi prepares
   * every call of a parallel batch (running `tool_call` hooks) before any
   * executes, so their changes land between this call's snapshots; those
   * tools already render their own diff.
   */
  excluded: Set<string>;
}

/** Built-in tools that write one known file (`input.path`) and show their own diff. */
const FILE_WRITERS = new Set(["edit", "write"]);

/**
 * Resolve symlinks on the longest existing ancestor: `write` may create the
 * file and its parent directories, and work trees are often reached through
 * symlinks (dotfiles).
 */
function realPath(path: string): string {
  const rest: string[] = [];
  for (let p = path; ; p = dirname(p)) {
    try {
      return join(realpathSync(p), ...rest);
    } catch {
      if (dirname(p) === p) return path;
      rest.unshift(basename(p));
    }
  }
}

/** `input.path` resolved the way pi's edit/write tools do (`@` prefix, `~`, cwd-relative). */
function toolPath(path: string, cwd: string): string {
  let p = path.startsWith("@") ? path.slice(1) : path;
  if (p === "~" || p.startsWith("~/")) p = join(homedir(), p.slice(1));
  return realPath(resolve(cwd, p));
}

/** Hard cap on stored patch lines, so one generator cannot flood the session. */
const MAX_LINES_PER_FILE = 400;

interface FileDiff {
  path: string;
  status: "A" | "M" | "D";
  /** Hunk lines in pi's renderDiff format: "+12 content" / "-12 content". */
  lines: string[];
  added: number;
  removed: number;
  binary: boolean;
  /** True when `lines` was cut at MAX_LINES_PER_FILE, or not collected at all. */
  truncated: boolean;
}

const newFile = (path: string): FileDiff => ({
  path,
  status: "M",
  lines: [],
  added: 0,
  removed: 0,
  binary: false,
  truncated: false,
});

/** Single-letter C escapes git uses in quoted paths, besides \\ and \". */
const C_ESCAPES: Record<string, string> = { a: "\x07", b: "\b", f: "\f", n: "\n", r: "\r", t: "\t", v: "\v" };

/**
 * Unquote git's C-style quoted paths: "\303\274 \"q\".txt" → ü "q".txt.
 * Octal escapes are raw UTF-8 bytes, so decoding runs over a byte-per-char
 * (latin1) view of the string.
 */
function unquote(path: string): string {
  if (path.length < 2 || !path.startsWith('"') || !path.endsWith('"')) return path;
  const bytes = Buffer.from(path.slice(1, -1), "utf8")
    .toString("latin1")
    .replace(/\\([0-7]{3}|.)/g, (_m, esc: string) =>
      esc.length === 3 ? String.fromCharCode(parseInt(esc, 8)) : (C_ESCAPES[esc] ?? esc),
    );
  return Buffer.from(bytes, "latin1").toString("utf8");
}

/**
 * Repo-relative path from a patch path token (`a/x`, `"b/\303\274"`,
 * `/dev/null`). Git appends a tab to `---`/`+++` names containing spaces.
 */
function patchPath(token: string, prefix: "a/" | "b/"): string {
  const path = unquote(token.replace(/\t$/, ""));
  return path.startsWith(prefix) ? path.slice(prefix.length) : path;
}

/** Convert a `git diff-tree -p --no-renames` patch into pi's renderDiff line format. */
function parsePatch(patch: string): FileDiff[] {
  const files: FileDiff[] = [];
  let cur: FileDiff | null = null;
  let oldNum = 0;
  let newNum = 0;
  let inHunk = false;

  const keep = (file: FileDiff, line: string) => {
    if (file.lines.length < MAX_LINES_PER_FILE) file.lines.push(line);
    else file.truncated = true;
  };

  for (const line of patch.split("\n")) {
    if (line.startsWith("diff --git ")) {
      // Path comes from the --- / +++ lines that follow; this header fallback
      // covers patches without them (empty or binary files). With
      // --no-renames both header paths are the same length ("a/x b/x"), so
      // the b-side is the second half, quoted or not.
      const rest = line.slice("diff --git ".length);
      cur = newFile(rest.length % 2 ? patchPath(rest.slice((rest.length + 1) / 2), "b/") : rest);
      files.push(cur);
      inHunk = false;
      continue;
    }
    if (!cur) continue;

    if (line.startsWith("new file mode")) cur.status = "A";
    else if (line.startsWith("deleted file mode")) cur.status = "D";
    else if (line.startsWith("Binary files ") || line === "GIT binary patch") cur.binary = true;
    else if (!inHunk && (line.startsWith("--- ") || line.startsWith("+++ "))) {
      const path = patchPath(line.slice(4), line[0] === "-" ? "a/" : "b/");
      if (path !== "/dev/null") cur.path = path;
    } else if (line.startsWith("@@")) {
      const m = line.match(/^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@/);
      if (!m) continue;
      oldNum = Number(m[1]);
      newNum = Number(m[2]);
      inHunk = true;
    } else if (!inHunk) continue;
    else if (line[0] === "+") {
      cur.added++;
      keep(cur, `+${newNum++} ${line.slice(1)}`);
    } else if (line[0] === "-") {
      cur.removed++;
      keep(cur, `-${oldNum++} ${line.slice(1)}`);
    } else if (line[0] === " ") {
      keep(cur, ` ${oldNum++} ${line.slice(1)}`);
      newNum++;
    }
  }

  return files;
}

/**
 * File list without hunks, for patches too large to collect: combines
 * `git diff-tree -r -z --no-renames --name-status` (status) with the same
 * call's `--numstat` (line counts; "-" for binary). `-z` keeps paths raw.
 */
function parseFileList(nameStatus: string, numstat: string): FileDiff[] {
  const files = new Map<string, FileDiff>();
  const fields = nameStatus.split("\0");
  for (let i = 0; i + 1 < fields.length; i += 2) {
    const status = fields[i];
    files.set(fields[i + 1], {
      ...newFile(fields[i + 1]),
      status: status === "A" || status === "D" ? status : "M",
      truncated: true,
    });
  }
  for (const record of numstat.split("\0")) {
    const m = record.match(/^(\d+|-)\t(\d+|-)\t(.*)$/s);
    const file = m && files.get(m[3]);
    if (!file) continue;
    file.binary = m[1] === "-";
    file.added = file.binary ? 0 : Number(m[1]);
    file.removed = file.binary ? 0 : Number(m[2]);
  }
  return [...files.values()];
}

/** Remove private GIT_DIRs left behind by a crashed session. */
function sweepStaleDirs(): void {
  const maxAgeMs = 24 * 60 * 60 * 1000;
  try {
    for (const name of readdirSync(tmpdir())) {
      if (!name.startsWith(DIR_PREFIX)) continue;
      const path = join(tmpdir(), name);
      try {
        if (Date.now() - statSync(path).mtimeMs > maxAgeMs) {
          rmSync(path, { recursive: true, force: true });
        }
      } catch {
        // raced with another session; ignore
      }
    }
  } catch {
    // no tmpdir access; nothing to sweep
  }
}

/**
 * Repository roots below `base` (excluding `base`), breadth-first with one
 * parallel readdir per level. A `.git` entry (dir or worktree file) marks a
 * root and stops descent; symlinks and SKIP_DIRS are never entered.
 */
async function findNestedRepos(base: string): Promise<string[]> {
  const found: string[] = [];
  let level = [base];
  let budget = NESTED_MAX_DIRS;
  for (let depth = 0; depth <= NESTED_DEPTH && level.length > 0 && budget > 0; depth++) {
    const dirs = level.slice(0, budget);
    budget -= dirs.length;
    const listings = await Promise.all(dirs.map((dir) => readdir(dir, { withFileTypes: true }).catch(() => [])));
    level = [];
    listings.forEach((entries, i) => {
      if (depth > 0 && entries.some((e) => e.name === ".git")) found.push(dirs[i]);
      else for (const e of entries) if (e.isDirectory() && !SKIP_DIRS.has(e.name)) level.push(join(dirs[i], e.name));
    });
  }
  return found.slice(0, NESTED_MAX_REPOS);
}

/** Create a private GIT_DIR that borrows `objects` from the real repository. */
function createPrivateDir(objects: string, sha256: boolean): string | null {
  const dir = join(tmpdir(), `${DIR_PREFIX}${process.pid}-${Math.random().toString(16).slice(2, 10)}`);
  try {
    mkdirSync(join(dir, "objects", "info"), { recursive: true });
    mkdirSync(join(dir, "refs", "heads"), { recursive: true });
    writeFileSync(join(dir, "HEAD"), "ref: refs/heads/main\n");
    writeFileSync(
      join(dir, "config"),
      [
        "[core]",
        "\trepositoryformatversion = 0",
        "\tbare = false",
        "\tlogallrefupdates = false",
        ...(sha256 ? ["[extensions]", "\tobjectformat = sha256"] : []),
        "",
      ].join("\n"),
    );
    // Borrow the real repository's objects: unchanged blobs are never
    // rewritten, so a clean work tree costs zero object writes.
    writeFileSync(join(dir, "objects", "info", "alternates"), `${objects}\n`);
    return dir;
  } catch {
    return null;
  }
}

function renderEntry(
  data: DiffData,
  expanded: boolean,
  theme: Theme,
  keyHint: KeybindingHints["keyHint"],
): Box {
  const box = new Box(0, 0);
  const bullet = `${theme.fg("toolDiffContext", CONNECTOR)} `;
  const row = (text: string, indent = 0) => box.addChild(new Text(text, indent, 0));

  if (data.skipped) {
    row(bullet + theme.fg("dim", "file diff skipped for this git command"));
    return box;
  }

  let folded = false;
  const perFileLines = expanded ? Number.POSITIVE_INFINITY : config().perFileLines;
  for (const file of data.files) {
    const label = file.status === "A" ? "Created" : file.status === "D" ? "Deleted" : "Updated";
    const counts = file.binary
      ? theme.fg("dim", "(binary)")
      : [
          file.added > 0 ? theme.fg("toolDiffAdded", `+${file.added}`) : "",
          file.removed > 0 ? theme.fg("toolDiffRemoved", `-${file.removed}`) : "",
        ]
          .filter(Boolean)
          .join(" ");
    row(bullet + theme.fg("toolTitle", theme.bold(`${label} ${file.path}`)) + (counts ? ` ${counts}` : ""));

    if (file.binary || file.lines.length === 0) continue;
    // perFileLines 0 keeps hunks hidden until the entry is expanded.
    if (perFileLines <= 0) {
      folded = true;
      continue;
    }
    const slice = file.lines.slice(0, perFileLines);
    row(renderDiff(slice.join("\n")), INDENT);
    const hidden = file.lines.length - slice.length;
    if (hidden > 0) row(theme.fg("dim", `…${hidden} more lines`), INDENT);
    else if (file.truncated) row(theme.fg("dim", "…"), INDENT);
  }

  if (data.pathsOnly) row(bullet + theme.fg("dim", "patch too large to show; file list only"));
  if (data.omitted) {
    const n = data.omitted === 1 ? "1 file" : `${data.omitted} files`;
    row(bullet + theme.fg("dim", `${n} changed by a parallel edit/write call not shown`));
  }
  if (data.moreFiles > 0) {
    const more = data.moreFiles === 1 ? "1 more file" : `${data.moreFiles} more files`;
    row(bullet + theme.fg("dim", `${more} changed`));
  }
  if (folded) row(bullet + keyHint("app.tools.expand", "show diffs"));
  if (data.shared) {
    row(bullet + theme.fg("dim", "another bash command ran in this repository at the same time"));
  }
  return box;
}

export default function (pi: ExtensionAPI) {
  sweepStaleDirs();
  /** Keyed by both cwd and work tree root. */
  const repos = new Map<string, Repo>();
  const calls = new Map<string, CallState>();
  /** In-flight edit/write calls → real path of the file they target. */
  const writers = new Map<string, string>();
  /** Serializes git index work per repo; concurrent `git add` would race. */
  const locks = new Map<string, Promise<unknown>>();
  /** Repos with a bash call currently in flight, for the "shared" note. */
  const inFlight = new Map<string, number>();
  /** Nested repos per non-repo cwd; re-scanned after NESTED_TTL_MS to catch new repos. */
  const nested = new Map<string, { at: number; targets: Target[] }>();
  let closed = false;

  function lock<T>(key: string, fn: () => Promise<T>): Promise<T> {
    const next = (locks.get(key) ?? Promise.resolve()).then(fn, fn);
    locks.set(key, next.catch(() => undefined));
    return next;
  }

  async function git(args: string[], cwd?: string, maxBuffer?: number) {
    try {
      return await pi.exec("git", args, { cwd, timeout: GIT_TIMEOUT_MS, maxBuffer });
    } catch {
      return { code: -1, stdout: "" };
    }
  }

  /** Resolve (once) the repository containing cwd and prepare a private GIT_DIR. */
  async function repoFor(cwd: string): Promise<Repo | null> {
    const cached = repos.get(cwd);
    if (cached) return cached;

    const top = await git(["rev-parse", "--show-toplevel"], cwd);
    if (top.code !== 0) return null;
    const root = top.stdout.trim();
    let repo = repos.get(root);

    if (!repo) {
      const [common, format] = await Promise.all([
        git(["rev-parse", "--git-common-dir"], root),
        git(["rev-parse", "--show-object-format"], root),
      ]);
      if (common.code !== 0) return null;
      const commonDir = common.stdout.trim();
      const gitDir = isAbsolute(commonDir) ? commonDir : join(root, commonDir);
      const privateDir = createPrivateDir(join(gitDir, "objects"), format.stdout.trim() === "sha256");
      if (!privateDir) return null;
      repo = { root, realRoot: realPath(root), privateDir };
      repos.set(root, repo);
    }
    repos.set(cwd, repo);
    return repo;
  }

  /** cwd's own repository, or else the repositories nested below it. */
  async function targetsFor(cwd: string): Promise<Target[]> {
    const own = await repoFor(cwd);
    if (own) return [{ repo: own, prefix: "" }];
    const hit = nested.get(cwd);
    if (hit && Date.now() - hit.at < NESTED_TTL_MS) return hit.targets;
    const dirs = await findNestedRepos(cwd);
    const repos = await Promise.all(dirs.map(repoFor));
    const targets = dirs.flatMap((dir, i) => (repos[i] ? [{ repo: repos[i], prefix: relative(cwd, dir) }] : []));
    nested.set(cwd, { at: Date.now(), targets });
    return targets;
  }

  /** Stage the whole work tree into the private index and return its tree id. */
  function snapshotTree(repo: Repo): Promise<string | null> {
    return lock(repo.root, async () => {
      const add = await git(
        ["--git-dir", repo.privateDir, "--work-tree", repo.root, "add", "-A", "--", "."],
        repo.root,
      );
      if (add.code !== 0) return null;
      const tree = await git(["--git-dir", repo.privateDir, "write-tree"]);
      const sha = tree.stdout.trim();
      return tree.code === 0 && /^[0-9a-f]{40,64}$/.test(sha) ? sha : null;
    });
  }

  /**
   * Draw the patch inside the bash tool box, under its output, so the single
   * ctrl+o toggle expands output and diff together (Claude Code does this by
   * putting `bashEditDiff` on the tool result and rendering it as a child).
   */
  pi.registerToolRenderer((toolName, next) => {
    if (toolName !== "bash") return next();
    const base = next();
    const baseRenderResult = base?.renderResult;
    if (!baseRenderResult) return base;
    return {
      ...base,
      renderResult(result, options, theme, context) {
        const baseView = baseRenderResult(result, options, theme, context);
        const data = (result.details as { bashEditDiff?: DiffData } | undefined)?.bashEditDiff;
        if (!data) return baseView;
        const box = new Box(0, 0);
        if (baseView) box.addChild(baseView);
        box.addChild(renderEntry(data, options.expanded, theme, context.keyHint));
        return box;
      },
    };
  });

  pi.on("tool_call", async (event, ctx) => {
    // Observe only: never block or rewrite the call.
    if (FILE_WRITERS.has(event.toolName)) {
      const path = (event.input as { path?: unknown }).path;
      if (typeof path !== "string" || !path) return;
      const abs = toolPath(path, ctx.cwd);
      writers.set(event.toolCallId, abs);
      // Bash calls prepared earlier in this batch run alongside this one.
      for (const state of calls.values()) state.excluded.add(abs);
      return;
    }
    if (event.toolName !== "bash") return;
    const command = String((event.input as { command?: unknown }).command ?? "");
    const state: CallState = {
      targets: [],
      treeMoving: TREE_MOVING.test(command),
      counted: false,
      // Edit/write calls prepared earlier in this batch run alongside this one.
      excluded: new Set(writers.values()),
    };
    calls.set(event.toolCallId, state);

    const targets = await targetsFor(ctx.cwd);
    state.targets = targets;
    if (state.treeMoving) return;
    for (const { repo } of targets) inFlight.set(repo.root, (inFlight.get(repo.root) ?? 0) + 1);
    state.counted = true;
    // Fresh objects: `targets` may be the shared nested-scan cache.
    state.targets = await Promise.all(targets.map(async (t) => ({ ...t, before: await snapshotTree(t.repo) })));
  });

  /** Files changed in one repository since `before`, paths prefixed for display. */
  async function diffTarget({ repo, prefix, before }: Target, excluded: Set<string>) {
    if (!before) return null;
    const after = await snapshotTree(repo);
    if (!after || after === before) return null;

    const shared = (inFlight.get(repo.root) ?? 0) > 1;
    const range = ["--git-dir", repo.privateDir, "diff-tree", "-r", "--no-renames"];
    const diff = await git(
      [...range, "-p", "--no-color", "--no-ext-diff", "-U3", before, after],
      undefined,
      MAX_PATCH_BYTES,
    );
    let files: FileDiff[];
    let pathsOnly = false;
    if ("truncated" in diff && diff.truncated) {
      const [names, counts] = await Promise.all([
        git([...range, "-z", "--name-status", before, after]),
        git([...range, "-z", "--numstat", before, after]),
      ]);
      if (names.code !== 0 || counts.code !== 0) return null;
      files = parseFileList(names.stdout, counts.stdout);
      pathsOnly = true;
    } else if (diff.code === 0) files = parsePatch(diff.stdout);
    else return null;

    const kept = excluded.size ? files.filter((f) => !excluded.has(join(repo.realRoot, f.path))) : files;
    if (prefix) for (const file of kept) file.path = join(prefix, file.path);
    return { files: kept, omitted: files.length - kept.length, pathsOnly, shared };
  }

  /** Drop a bash call's bookkeeping; idempotent across tool_result / tool_execution_end. */
  function release(toolCallId: string): CallState | undefined {
    const state = calls.get(toolCallId);
    calls.delete(toolCallId);
    if (state?.counted) {
      state.counted = false;
      for (const { repo } of state.targets) {
        const n = (inFlight.get(repo.root) ?? 1) - 1;
        if (n <= 0) inFlight.delete(repo.root);
        else inFlight.set(repo.root, n);
      }
    }
    return state;
  }

  pi.on("tool_result", async (event) => {
    if (event.toolName !== "bash") return;
    const state = calls.get(event.toolCallId);
    if (!state?.targets.length) {
      release(event.toolCallId);
      return;
    }

    // `details` is persisted with the tool result and is never sent to the
    // model (providers read `content` only); keep the original fields.
    const withDiff = (bashEditDiff: DiffData) => ({
      details: {
        ...(typeof event.details === "object" && event.details !== null ? event.details : {}),
        bashEditDiff,
      },
    });

    try {
      if (state.treeMoving) return withDiff({ files: [], moreFiles: 0, shared: false, skipped: true });

      // One failing repository must not hide the others' diffs.
      const results = (
        await Promise.all(state.targets.map((t) => diffTarget(t, state.excluded).catch(() => null)))
      ).filter((r) => r !== null);
      const all = results.flatMap((r) => r.files);
      // Nothing left once parallel edits are removed: their own boxes cover it.
      if (all.length === 0 || closed) return;
      const files = all.slice(0, config().maxFiles);
      const pathsOnly = results.some((r) => r.pathsOnly);
      const omitted = results.reduce((n, r) => n + r.omitted, 0);
      return withDiff({
        files,
        moreFiles: all.length - files.length,
        shared: results.some((r) => r.shared),
        skipped: false,
        ...(pathsOnly ? { pathsOnly } : {}),
        ...(omitted ? { omitted } : {}),
      });
    } catch {
      // Never break the session for a display-only diff.
    } finally {
      release(event.toolCallId);
    }
  });

  // Fires for every call, including ones a `tool_call` hook blocked, which
  // never reach `tool_result`; without this their bookkeeping would leak.
  pi.on("tool_execution_end", async (event) => {
    writers.delete(event.toolCallId);
    release(event.toolCallId);
  });

  pi.on("session_shutdown", async () => {
    closed = true;
    for (const repo of new Set(repos.values())) {
      try {
        rmSync(repo.privateDir, { recursive: true, force: true });
      } catch {
        // best effort
      }
    }
    repos.clear();
    nested.clear();
    calls.clear();
    writers.clear();
    inFlight.clear();
  });
}
