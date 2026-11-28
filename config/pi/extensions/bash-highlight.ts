/**
 * Syntax-highlight bash tool command lines in the TUI.
 *
 * Registers a tool renderer resolver (pi.registerToolRenderer, pi 1.0.1+)
 * for the built-in `bash` tool. The tool itself is never re-registered, so
 * its description, schema, and prompt metadata stay exactly the built-in
 * ones; only renderCall is overridden, highlighting args.command with the
 * active theme's syntax colors (e.g. gruvbox). The resolver's next()
 * supplies the built-in renderResult (live output preview, elapsed timer,
 * truncation notices) and renderShell. Tools other than bash pass through
 * the resolver chain untouched.
 *
 * The "$" prompt prefix keeps the built-in bold toolTitle styling and is never
 * passed to the highlighter.
 *
 * Long commands are folded to `commandLines` screen rows (default 2, 0
 * disables folding) while the row is collapsed; expanding it (ctrl+o) always
 * shows the whole command. Folding measures wrapped rows, not newlines, so the
 * cap tracks the space actually used at the current terminal width. Config
 * lives in `~/.pi/agent/bash-highlight.json`.
 */

import { readFileSync, statSync } from "node:fs";
import { join } from "node:path";
import {
  getAgentDir,
  highlightCode,
  type ExtensionAPI,
  type KeybindingHints,
  type Theme,
} from "@earendil-works/pi-coding-agent";
import { type Component, wrapTextWithAnsi } from "@earendil-works/pi-tui";

const CONFIG_PATH = join(getAgentDir(), "bash-highlight.json");
const DEFAULT_COMMAND_LINES = 2;
let configCache: { mtimeMs: number; commandLines: number } | undefined;

/** `commandLines` from the config file (re-read on mtime change), defaulting when absent or invalid. */
function commandLines(): number {
  try {
    const { mtimeMs } = statSync(CONFIG_PATH);
    if (configCache?.mtimeMs !== mtimeMs) {
      const n: unknown = JSON.parse(readFileSync(CONFIG_PATH, "utf-8")).commandLines;
      configCache = { mtimeMs, commandLines: typeof n === "number" && n >= 0 ? Math.floor(n) : DEFAULT_COMMAND_LINES };
    }
    return configCache.commandLines;
  } catch {
    return DEFAULT_COMMAND_LINES;
  }
}

/**
 * Command line folded to `cap` *screen rows* at the current width.
 *
 * Wrapping is done here instead of in a prebuilt Text so the cap tracks the
 * terminal width: two logical lines can occupy eight rows, and folding by
 * newlines would defeat the space saving the fold exists for.
 *
 * The built-in renderCall still runs so the row's elapsed timer keeps
 * working. It reuses `context.lastComponent` and calls setText() on it, which
 * this component accepts and ignores; `view` carries the highlighted text.
 */
class FoldedCommand implements Component {
  view?: {
    colored: string;
    /** Rides on the last visible row (the marker when folded), so it stays visible. */
    suffix: string;
    /** Max rows before folding; 0 disables folding. */
    cap: number;
    theme: Theme;
    keyHint: KeybindingHints["keyHint"];
  };

  setText(_text: string): void {}
  invalidate(): void {}

  render(width: number): readonly string[] {
    const rows = wrapTextWithAnsi(this.view?.colored ?? "", width);
    if (!this.view) return rows;
    const { suffix, cap, theme, keyHint } = this.view;

    if (cap >= 1 && rows.length > cap) {
      // Same shape as pi's tool renderers: "... (N more lines, ctrl+o to expand)".
      const marker =
        theme.fg("muted", `... (${rows.length - cap} more lines, `) +
        keyHint("app.tools.expand", "to expand") +
        theme.fg("muted", ")");
      return [...rows.slice(0, cap), marker + suffix];
    }
    if (suffix && rows.length > 0) rows[rows.length - 1] += suffix;
    return rows;
  }
}

// The bundled bash grammar colors these words (derived empirically from
// highlightCode): control keywords, literals, and bash + zsh builtins.
// Control keywords legitimately appear mid-command ("for x in ...", "; then"),
// so they are only masked in non-command positions. Everything else only
// acts as a keyword in command position and is additionally masked in
// argument position ("git log", "npm test").
const CONTROL_KEYWORDS = [
  "if", "then", "else", "elif", "fi", "for", "while", "until", "in",
  "do", "done", "case", "esac", "function",
];

const BUILTIN_WORDS = [
  "alias", "autoload", "bg", "bind", "bindkey", "break", "builtin", "bye",
  "caller", "cap", "cd", "chdir", "clone", "command",
  "comparguments", "compcall", "compctl", "compdescribe", "compfiles",
  "compgroups", "compquote", "comptags", "comptry", "compvalues", "continue",
  "declare", "dirs", "disable", "disown", "echo", "echotc", "echoti",
  "emulate", "enable", "eval", "exec", "exit", "export", "false", "fc", "fg",
  "float", "functions", "getcap", "getln", "getopts", "hash", "help",
  "history", "integer", "jobs", "kill", "let", "limit", "local", "log",
  "logout", "mapfile", "noglob", "popd", "print", "printf", "pushd",
  "pushln", "pwd", "read", "readarray", "readonly", "rehash", "return",
  "sched", "set", "setcap", "setopt", "shopt", "shift", "source", "stat",
  "suspend", "test", "times", "trap", "ttyctl", "true", "type", "typeset",
  "ulimit", "umask", "unalias", "unfunction", "unhash", "unlimit", "unset",
  "unsetopt", "vared", "wait", "whence", "where", "which", "zcompile",
  "zformat", "zftp", "zle", "zmodload", "zparseopts", "zprof", "zpty",
  "zregexparse", "zsocket", "zstyle", "ztcp",
];

// A keyword-looking word preceded by "/", ".", "-" or "=" is never real
// keyword usage: /usr/local, ~/.local/share, --help, NODE_ENV=test. Prefix
// match, no word boundary: alternation order decides "/done" (masks "do").
const AFTER_DELIMITER_RE = new RegExp(
  `([/.=-])(${[...CONTROL_KEYWORDS, ...BUILTIN_WORDS].join("|")})`,
  "g",
);

// Words that legitimately introduce a following command: the word after
// them stays colored ("while read -r x", "if true", "sudo env").
const COMMAND_INTRODUCERS = [
  "if", "while", "until", "elif", "else", "then", "do", "time", "sudo",
  "nohup",
];

// Argument position: another word + space before ("git log", "npm test"),
// where that word is not a command introducer. Command position (command
// start, or after ";", "|", "&&", "{") does not match and keeps its color.
const ARGUMENT_POSITION_RE = new RegExp(
  `(?<=\\w )(?<!\\b(?:${COMMAND_INTRODUCERS.join("|")}) )` +
    `(${BUILTIN_WORDS.join("|")})(?![\\w-])`,
  "g",
);

// Private-use chars survive tokenization uncolored and cannot appear in
// real commands. One char per masked word.
const MASK_BASE = 0xe000;
const MASK_LIMIT = 256;

// Quoted-delimiter heredocs (<<'EOF', <<"EOF") are the one heredoc form the
// bundled bash grammar cannot parse: its begin regex requires a word
// character right after "<<", so quoted markers never engage the heredoc
// rule and the body gets bash-tokenized ("local x = 1" colored as keywords).
// Replace the body with a mask before highlighting and restore it wrapped in
// the theme's string color, matching the grammar's native rendering of
// unquoted heredocs. Unquoted forms are left to the grammar. Unterminated
// heredocs (args still streaming) are left alone.
const HEREDOC_START_RE =
  /(?<!<)<<-?\s*(?:'([A-Za-z_]\w*)'|"([A-Za-z_]\w*)")/;

type MaskEntry = { text: string; asString?: boolean };

function extractHeredocBodies(command: string, register: (body: string) => string): string {
  const lines = command.split("\n");
  for (let i = 0; i < lines.length; i++) {
    const m = lines[i].match(HEREDOC_START_RE);
    if (!m) continue;
    const delim = m[1] ?? m[2];
    const end = lines.findIndex((line, j) => j > i && line.trim() === delim);
    if (end > i + 1) {
      // Body and terminator both restore as string-colored so quoted
      // heredocs match the native unquoted rendering (green delimiters and
      // body). They collapse to two entries, which the loop then skips.
      lines.splice(i + 1, end - i, register(lines.slice(i + 1, end).join("\n")), register(lines[end]));
      i += 2;
    }
  }
  return lines.join("\n");
}

function maskNonCommandKeywords(command: string): { masked: string; words: MaskEntry[] } {
  const words: MaskEntry[] = [];
  const mask = (text: string, asString?: boolean) => {
    if (words.length >= MASK_LIMIT) return text;
    words.push({ text, asString });
    return String.fromCharCode(MASK_BASE + words.length - 1);
  };

  const masked = extractHeredocBodies(command, (body) => mask(body, true))
    .replace(AFTER_DELIMITER_RE, (_m, delim: string, word: string) => delim + mask(word))
    .replace(ARGUMENT_POSITION_RE, (_m, word: string) => mask(word));
  return { masked, words };
}

function unmask(styled: string, words: MaskEntry[], theme: Theme): string {
  return styled.replace(/[\uE000-\uE0FF]/g, (ch) => {
    const entry = words[ch.charCodeAt(0) - MASK_BASE];
    if (!entry) return "";
    return entry.asString ? theme.fg("syntaxString", entry.text) : entry.text;
  });
}

/** Highlighted command text, without the "$ " prefix. */
function highlightCommand(command: unknown, theme: Theme): string {
  if (typeof command !== "string") return theme.fg("error", "[invalid command arg]");
  // Arguments still streaming in.
  if (command === "") return theme.fg("toolOutput", "...");
  // Highlight as a single block so multi-line constructs (heredocs, line
  // continuations) tokenize correctly. Bold composes with the token colors
  // because theme.fg() resets only the foreground (\x1b[39m), never the full
  // SGR state.
  const { masked, words } = maskNonCommandKeywords(command);
  return unmask(theme.bold(highlightCode(masked, "bash").join("\n")), words, theme);
}

export default function (pi: ExtensionAPI) {
  pi.registerToolRenderer((toolName, next) => {
    if (toolName !== "bash") return next();

    // Inherit the built-in renderResult (live output preview, elapsed
    // timer, truncation notices) and renderShell; override only renderCall.
    const base = next();
    return {
      ...base,

      renderCall(args, theme, context) {
        // Run the built-in renderCall so the row's elapsed timer starts; it
        // reuses context.lastComponent, which is our component on later calls.
        base?.renderCall?.(args, theme, context);

        const { command, timeout } = (args ?? {}) as { command?: unknown; timeout?: number };
        const component =
          context.lastComponent instanceof FoldedCommand ? context.lastComponent : new FoldedCommand();
        component.view = {
          colored: theme.fg("toolTitle", theme.bold("$ ")) + highlightCommand(command, theme),
          suffix: timeout ? theme.fg("muted", ` (timeout ${timeout}s)`) : "",
          cap: context.expanded ? 0 : commandLines(),
          theme,
          keyHint: context.keyHint,
        };
        return component;
      },
    };
  });
}
