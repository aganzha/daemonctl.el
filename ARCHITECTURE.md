# daemonctl.el — Architecture

Single-file Emacs package (`daemonctl.el`, ~480 lines, `lexical-binding: t`, requires Emacs 30.2) that lets a user discover, connect to, create and kill running Emacs daemons. Located at `/home/aganzha/daemonctl/`. No dependencies on third-party packages (embark was removed; vertico is NOT a dependency — the package works with any completion UI).

## Core concepts

- **A daemon IS its socket name.** Daemons are discovered via `ps aux` (any `emacs --daemon=NAME` / `--daemon` process), then mapped onto real unix sockets found in the socket dir (`daemonctl--socket-dir`: `daemonctl-socket-dir` or `$XDG_RUNTIME_DIR/emacs` or `$TMPDIR/emacs$UID`). Socket validity is checked by `daemonctl--socket-p` (`file-socket-p`, with a fallback reading the mode string's leading `s`). There is no rename: name == socket filename.
- **`daemonctl--alist`** is the session cache: alist of `(display-string . socket-path)`. Display strings are propertized with `daemonctl--socket` = full socket path (set in `daemonctl--daemons`). Refreshed at every `daemonctl` invocation.
- **External processes** do all real work: `emacs --daemon=NAME` to create, `emacsclient -s SOCKET -e "(save-buffers-kill-emacs)"` to kill, `emacsclient -n -c -s SOCKET` to attach.

## Entry point: `daemonctl` (interactive, bound `C-c a` via user's use-package)

1. Collects daemons into `daemonctl--alist`. If none, offers start via `y-or-n-p`.
2. Opens `completing-read` with a custom completion table (`daemonctl--completion-table`, category `daemonctl-category`) over the daemon names.
3. In the minibuffer setup hook, binds two keys **on `minibuffer-local-map`**:
   - `M-c` → `daemonctl-new-daemon` (create)
   - `M-k` → `daemonctl--kill-from-minibuffer` (kill)
   `minibuffer-local-map` is used (not `minibuffer-local-completion-map`) because `vertico-map` is a **copy** of the base maps made at vertico load time — later changes to the parents never reach vertico; `minibuffer-local-map` bindings DO work under vertico. Unmodified letters are NOT bound: they must remain usable as filter input.
4. On RET / successful selection, attaches via `daemonctl--attach`.

**CRITICAL Emacs gotchas learned here (do not regress):**

- `exit-minibuffer` works by `throw` — **any code after it in the same command never runs**. Pattern: schedule work with `(run-at-time 0 nil #'fn args)` BEFORE `(delete-minibuffer-contents)` + `(exit-minibuffer)`.
- A `run-at-time 0` timer fired while a minibuffer is still open fails with "Command attempted to use minibuffer while in minibuffer" — that's why actions exit the minibuffer first, then act from the timer.
- The completion API exposes exactly **one selection: the minibuffer input**. There is no portable way to ask "which candidate is highlighted" — that's UI-internal state (vertico keeps it in `vertico--index`; stock UI keeps it as point position in a plain-text `*Completions*` buffer). Accepted convention: **arrows → TAB → action** (TAB copies the highlighted candidate into the input in every UI). Typed input is the selection: exact name → that daemon; unique prefix → that daemon; empty/ambiguous → refuse (message, never guess — a guessing fallback once killed the wrong daemon).
- `C-c` is a prefix key in every keymap — pressing it inside a keymap waits for the rest of the chord; single-key actions must use non-prefix bindings like `M-c`/`M-k`.

## Kill flow

`M-k` → `daemonctl--selected-candidate` (exact match, then unique prefix; empty/ambiguous → nil + message, aborts) → schedule `daemonctl--kill-daemon` → exits minibuffer with cleared input → timer runs `daemonctl--kill-daemon` (yes-or-no-p confirm → `emacsclient -e (save-buffers-kill-emacs)` → message).

Removed on purpose: the "Kill which emacs daemon:" second `completing-read` prompt (user hates redundant questions) and the `completion-list-mode-map` binding (was for stock-UI Completions buffer; dead under vertico and pollutes a shared map).

## New-daemon flow

`M-c` → `daemonctl-new-daemon` → if `(minibufferp)`: schedule `daemonctl--new-daemon-at-top`, clear input, exit → timer prompts "New emacs daemon name: ", validates (`[A-Za-z0-9_.-]+`, non-empty, not existing), strips `DISPLAY`/`WAYLAND_DISPLAY`/`GDK_BACKEND`/`XDG_SESSION_TYPE`/`QT_QPA_PLATFORM` from `process-environment` (a pgtk daemon inheriting DISPLAY connects GTK and dies when its first client frame fails), starts `emacs --daemon=NAME`, waits for the socket (`daemonctl--wait-for-daemon`, 15s).

## Mode-line indicator

Shows the current daemon's socket name in red at the END of the global mode line. The supported extension point is `mode-line-misc-info` (part of default `mode-line-format`, sits before `mode-line-end-spaces` — appending AFTER that filler is invisible, hence earlier failures). `daemonctl--update-mode-line` idempotently removes and re-appends `'(:eval (daemonctl--socket-indicator))` with `'append`, gated by `daemonctl-mode-line-indicator`, then `force-mode-line-update` on all frames. Installed from `after-init-hook` via `daemonctl--enable-mode-line`; in daemons re-run from `server-after-make-frame-hook` (socket name isn't final until first client frame).

`daemonctl--socket-indicator`: red (`(:foreground "red")`) `"[NAME] "` propertized with `help-echo`; empty string when not a daemon.

## Debugging

Extensive `(message "daemonctl: ...")` traces throughout: socket dir, ps lines, matched names, socket probes, candidates, "binding" confirmation at minibuffer setup, selection resolution (exact/prefix/empty), kill target and alist, new-daemon name. Debug via `*Messages*`. NOTE: user tests by starting fresh `emacs --daemon=NAME` + `emacsclient`; **never byte-compile the file** — a stale `daemonctl.elc` next to the source once shadowed the .el and caused a long "it doesn't work" detour.

## History / removed features (context)

- embark actions keymap (`daemonctl-map`, `embark-keymap-alist` registration, `daemonctl-kill-daemon` interactive variant) — removed; minibuffer keys replaced it.
- `daemonctl-category` defcustom still exists and is used for the completion table metadata (marginalia annotation); no embark dispatch anymore.
