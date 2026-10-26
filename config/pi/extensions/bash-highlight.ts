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
 */

import { highlightCode, type ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { Text } from "@earendil-works/pi-tui";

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

// A keyword-looking word preceded by one of these is never real keyword
// usage: /usr/local, ~/.local/share, --help, NODE_ENV=test.
const NON_COMMAND_DELIMITERS = ["/", ".", "-", "="];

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
  const out: string[] = [];
  let i = 0;
  while (i < lines.length) {
    const line = lines[i];
    const m = line.match(HEREDOC_START_RE);
    if (m) {
      const delim = m[1] ?? m[2];
      let end = -1;
      for (let j = i + 1; j < lines.length; j++) {
        if (lines[j].trim() === delim) {
          end = j;
          break;
        }
      }
      if (end > i + 1) {
        // Body and terminator both restore as string-colored so quoted
        // heredocs match the native unquoted rendering (green delimiters
        // and body).
        out.push(line, register(lines.slice(i + 1, end).join("\n")), register(lines[end]));
        i = end + 1;
        continue;
      }
    }
    out.push(line);
    i++;
  }
  return out.join("\n");
}

function maskNonCommandKeywords(command: string): { masked: string; words: MaskEntry[] } {
  const words: MaskEntry[] = [];
  const nextMask = (entry: MaskEntry) => {
    if (words.length >= MASK_LIMIT) return entry.text;
    words.push(entry);
    return String.fromCharCode(MASK_BASE + words.length - 1);
  };

  let masked = extractHeredocBodies(command, (body) => nextMask({ text: body, asString: true }));
  for (const word of [...CONTROL_KEYWORDS, ...BUILTIN_WORDS]) {
    for (const delim of NON_COMMAND_DELIMITERS) {
      masked = masked.replaceAll(delim + word, () => delim + nextMask({ text: word }));
    }
  }
  masked = masked.replace(ARGUMENT_POSITION_RE, (_match, word: string) => nextMask({ text: word }));
  return { masked, words };
}

function unmaskPathSegments(styled: string, words: MaskEntry[], theme: { fg: (color: string, text: string) => string }): string {
  return styled.replace(/[\uE000-\uE0FF]/g, (ch) => {
    const entry = words[ch.charCodeAt(0) - MASK_BASE];
    if (!entry) return "";
    return entry.asString ? theme.fg("syntaxString", entry.text) : entry.text;
  });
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
        // The built-in renderCall starts the row's elapsed timer and returns
        // the reusable Text component; fall back if no base renderer exists.
        const text =
          (base?.renderCall?.(args, theme, context) as Text | undefined) ??
          context.lastComponent ??
          new Text("", 0, 0);
        const prefix = theme.fg("toolTitle", theme.bold("$ "));
        const command = args?.command;

        let line: string;
        if (typeof command !== "string") {
          line = prefix + theme.fg("error", "[invalid command arg]");
        } else if (command === "") {
          // Arguments still streaming in.
          line = prefix + theme.fg("toolOutput", "...");
        } else {
          // Highlight as a single block so multi-line constructs (heredocs,
          // line continuations) tokenize correctly. Bold composes with the
          // token colors because theme.fg() resets only the foreground
          // (\x1b[39m), never the full SGR state.
          const { masked, words } = maskNonCommandKeywords(command);
          const highlighted = theme.bold(highlightCode(masked, "bash").join("\n"));
          line = prefix + unmaskPathSegments(highlighted, words, theme);
        }

        if (args?.timeout) {
          line += theme.fg("muted", ` (timeout ${args.timeout}s)`);
        }

        text.setText(line);
        return text;
      },
    };
  });
}
