# ai-suggest

On-device command suggestions for zsh, in any terminal. When a command fails, Apple's
on-device model proposes one command, shown as grey ghost text at the next
prompt:

```
➜  proj git:(main) gti status
zsh: command not found: gti
➜  proj git:(main) git status        <- grey, not yet typed
```

Press `Tab` or the right arrow to accept it into the prompt, then edit it or press Enter. It is
never run for you. Typing over it works too: the ghost text stays while what
you type matches it and disappears when it doesn't.

## Requirements

- macOS with Apple Intelligence turned on and Apple's `fm` CLI at
  `/usr/bin/fm`. Built and tested on macOS 27.2. Run `fm models` to check that
  `system` is listed as available. If `fm` has never been run on the machine,
  accept its terms once with `sudo fm license`.
- zsh (tested on 5.9) and `jq` (macOS ships it at `/usr/bin/jq`).
- Optional: [Rex](https://superlogical.com/rex). Inside a Rex pane the failed
  command's output is read with `rex capture` and sent to the model. In any
  other terminal the model only sees the command and its exit code.

If any of these is missing the file does nothing. It never prints an error and
never slows the prompt down.

## Install

Add one line to `~/.zshrc`, after oh-my-zsh or any other framework:

```zsh
[[ -r ~/Code/Personal/rex-ai-suggestion/ai-suggest.zsh ]] && source ~/Code/Personal/rex-ai-suggestion/ai-suggest.zsh
```

The `-r` test keeps shell startup silent if the folder is ever moved or
deleted. Open a new shell, then run `ai-suggest status` to see the
configuration in effect.

## How it behaves

- A `preexec` hook records the command and its start time. A `precmd` hook
  reads the exit code.
- On a non-zero exit, a background worker sends the model the command, exit
  code, working directory, git branch, and the last lines of output. The
  prompt never waits for it.
- The reply has to be a JSON object with an explanation and a command.
  Anything else is discarded and nothing is shown.
- The suggestion is dropped if you have started typing or have run another
  command, and the model call is cancelled.
- Ghost text is never left in the scrollback: it is cleared when you press
  Enter or Ctrl-C.
- Nothing is shown when the model has no command to offer, or offers the
  command that just failed.

Commands are never wrapped or re-run, and their stdout and stderr are not
touched.

## Configuration

Set these in `~/.zshrc`, before or after the `source` line, or change them in a
running shell.

| Variable | Default | Meaning |
| --- | --- | --- |
| `AI_SUGGEST_ENABLED` | `1` | `0` turns suggestions off. |
| `AI_SUGGEST_ON_SUCCESS` | `0` | `1` also suggests a next command after successful commands. |
| `AI_SUGGEST_TIMEOUT` | `8` | Seconds before a model call is abandoned. |
| `AI_SUGGEST_MAX_LINES` | `20` | Lines of command output sent to the model. `0` sends none. |
| `AI_SUGGEST_STYLE` | `inline` | `inline`: ghost text at the prompt. `lines`: two dim lines above the prompt, the explanation and the command. `both`: the explanation line above and the ghost text. |
| `AI_SUGGEST_ACCEPT_KEYS` | `^I ^[[C ^[OC` | Keys that accept the ghost text: Tab and right arrow (terminals send either code). Space-separated. Read when the file is sourced. |
| `AI_SUGGEST_GHOST_HIGHLIGHT` | `fg=8` | How ghost text is drawn, in zsh `region_highlight` syntax, such as `fg=244` or `fg=8,underline`. |
| `AI_SUGGEST_KEY` | `^G` | Key that inserts the last suggested command, in any style. Read when the file is sourced. |
| `AI_SUGGEST_IGNORE` | see below | Commands that never trigger a suggestion. |
| `AI_SUGGEST_IGNORE_CODES` | `130 146 148` | Exit codes that are not failures: Ctrl-C, and Ctrl-Z on macOS and Linux. |
| `AI_SUGGEST_DEBUG_LOG` | empty | A file path. One line is appended per request, with its latency and outcome. |

The default ignore list is the commands where a non-zero exit is normal:

```
grep egrep fgrep zgrep rg ag ack diff colordiff cmp test [ [[ (( false pgrep which whence type fzf
```

To add to it, put this after the `source` line:

```zsh
AI_SUGGEST_IGNORE+=" terraform ping"
```

A command is ignored when the first command on the line, or the last one in a
pipeline or `&&` list, is on the list. `cat log | grep error` is ignored
because of `grep`. Prefixes such as `sudo` and `env VAR=x` are skipped, and
aliases are expanded first.

## Commands

```
ai-suggest                       toggle suggestions for this session
ai-suggest on | off
ai-suggest success on | off      toggle next-command suggestions after successes
ai-suggest status                show the configuration in effect
```

Changes made with `ai-suggest` last until the shell exits.

## Keybindings

`Tab` or the right arrow accepts the ghost text when the cursor is at the end
of the line. Otherwise, or when there is no ghost text, each key does what it
did before the file was sourced: `Tab` completes and the right arrow moves the
cursor. To change the keys, set `AI_SUGGEST_ACCEPT_KEYS` before the `source`
line, in `bindkey` notation:

```zsh
AI_SUGGEST_ACCEPT_KEYS='^[[C ^[OC ^F'    # right arrow and Ctrl-F, not Tab
```

`Ctrl-G` inserts the last suggestion at the cursor, in any style, even after
the ghost text is gone. Change it with `AI_SUGGEST_KEY`:

```zsh
AI_SUGGEST_KEY='^[s'    # Alt-S
```

The widgets are `ai-suggest-accept` and `ai-suggest-insert` if you prefer to
bind them yourself. `Ctrl-G` is zsh's `send-break` by default, so that binding
is replaced.

Source this file after any plugin that binds `Tab`, such as fzf-tab, so that
it can hand `Tab` on to that plugin.

## Privacy

Nothing leaves the machine. The model call is pinned to
`fm respond --model system`, which stays on-device even if `fm` has been
configured with a cloud provider. There is no cloud fallback: if the model is
unavailable, nothing is shown.

## Limits

- The on-device model is small. It is good at typos, misspelled subcommands,
  missing files and errors whose output already names the fix. It can be wrong
  on anything unusual, so read a suggestion before you run it.
- Output capture finds the failed command by looking for the line it was typed
  on. A right-hand prompt (`RPROMPT`) that stays on that line prevents the
  match, and the model then gets the last lines of the screen instead.
- Suggestions come from terminal output, which can contain text from files and
  web pages. Treat a suggested command like one a stranger handed you.
- Ghost text uses zsh's `POSTDISPLAY`, which zsh-autosuggestions also uses.
  With both loaded, they overwrite each other's text. Use
  `AI_SUGGEST_STYLE=lines` in that case.
- Clearing ghost text on Ctrl-C needs a short-lived `TRAPINT`. If your shell
  already traps INT, that trap is left alone, and ghost text you Ctrl-C past
  stays in the scrollback.

## Uninstall

Remove the line from `~/.zshrc`, delete this folder, and open a new shell.
Nothing else is installed. The only file written is `AI_SUGGEST_DEBUG_LOG`,
if you set it. A temporary file in `$TMPDIR` is also written and deleted
straight away when ghost text is shown, to check your INT trap.

## License

MIT. See [LICENSE](LICENSE).
