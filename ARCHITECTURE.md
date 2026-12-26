# daemonctl.el — Architecture

Single-file Emacs package (`daemonctl.el`, ~1030 lines, `lexical-binding: t`, requires Emacs 30.2) that lets a user discover, connect to, create and kill running Emacs daemons, and persists/restores each daemon's session state (desktop.el). Located at `~/daemonctl/`. No dependencies on third-party packages (vertico is NOT a dependency — the package works with any completion UI).

## Core concepts

- **A daemon IS its socket name.** Discovery is glob-first: the socket dir (`daemonctl--socket-dir`: `daemonctl-socket-dir` or `$XDG_RUNTIME_DIR/emacs` or `$TMPDIR/emacs$UID`) is listed, names filtered against the `server-name` charset (`daemonctl--socket-name-regexp`), and each candidate verified live with `daemonctl--socket-p` (`file-socket-p`, fallback on the mode string's leading `s` — drops stale sockets from crashed daemons). When the process table exposes args (`list-system-processes`/`process-attributes`, no `ps` subprocess — replaced the old `ps aux` scraping and its brittle column-counting regexp), the glob is narrowed to names with a running `emacs --daemon=NAME` process (`daemonctl--daemon-names`); on platforms without process args the glob is used as-is. There is no rename: name == socket filename.
- **`daemonctl--alist`** is the session cache: alist of `(display-string . socket-path)`. Display strings are the daemon name plus the extra columns of `daemonctl-candidate-columns`, aligned to per-column max widths; propertized with `daemonctl--socket` = full socket path (set in `daemonctl--daemons`). Refreshed at every `daemonctl` invocation. Because display string != daemon name, all consumers resolve the socket via the `daemonctl--socket` text property FIRST, alist lookup as fallback (attach + kill both do this).
- **External processes** do all real work: `emacs --daemon=NAME` to create, `emacsclient -s SOCKET -e daemonctl-kill-expression` to kill, `emacsclient -n -c -s SOCKET` to attach.

## Entry point: `daemonctl` (interactive, bound `C-c a` via user's use-package)

1. Collects daemons into `daemonctl--alist`. If none, offers start via `y-or-n-p`.
2. Opens `completing-read` with a custom completion table (`daemonctl--completion-table`, category `daemonctl-category`) over the daemon names.
3. In the minibuffer setup hook, binds two keys **on `minibuffer-local-map`**:
   - `M-c` → `daemonctl-new-daemon` (create)
   - `M-k` → `daemonctl--kill-from-minibuffer` (kill)
   `minibuffer-local-map` is used (not `minibuffer-local-completion-map`) because `vertico-map` is a **copy** of the base maps made at vertico load time — later changes to the parents never reach vertico; `minibuffer-local-map` bindings DO work under vertico. Unmodified letters are NOT bound: they must remain usable as filter input.
4. On RET / successful selection, attaches via `daemonctl--attach` (socket from the `daemonctl--socket` text property of the chosen display string).

**Candidate columns.** `daemonctl-candidate-columns` is a list of functions (socket-path → string). `daemonctl--column-widths` measures each column's max width across candidates; `daemonctl--format-daemon-candidate` appends the values space-separated, padded with `truncate-string-to-width` so columns line up. Default column: `daemonctl--column-current-line` — first 80 chars of the current line of the daemon's **displayed buffer** (see "Live line column" below for why it is NOT the MRU file buffer and NOT `current-buffer`). Adding a column function later = append to the defcustom list.

**CRITICAL Emacs gotchas learned here (do not regress):**

- `exit-minibuffer` works by `throw` — **any code after it in the same command never runs**. Pattern: schedule work with `(run-at-time 0 nil #'fn args)` BEFORE `(delete-minibuffer-contents)` + `(exit-minibuffer)`.
- A `run-at-time 0` timer fired while a minibuffer is still open fails with "Command attempted to use minibuffer while in minibuffer" — that's why actions exit the minibuffer first, then act from the timer.
- The completion API exposes exactly **one selection: the minibuffer input**. There is no portable way to ask "which candidate is highlighted" — that's UI-internal state (vertico keeps it in `vertico--index`; stock UI keeps it as point position in a plain-text `*Completions*` buffer). Accepted convention: **arrows → TAB → action** (TAB copies the highlighted candidate into the input in every UI). Typed input is the selection: exact name → that daemon; unique prefix → that daemon; empty/ambiguous → refuse (message, never guess — a guessing fallback once killed the wrong daemon).
- `C-c` is a prefix key in every keymap — pressing it inside a keymap waits for the rest of the chord; single-key actions must use non-prefix bindings like `M-c`/`M-k`.

## Kill flow

`M-k` → `daemonctl--selected-candidate` (exact match, then unique prefix; empty/ambiguous → nil + message, aborts) → schedule `daemonctl--kill-daemon` → exits minibuffer with cleared input → timer runs `daemonctl--kill-daemon` (yes-or-no-p confirm → `emacsclient -e ...` → message).

**The kill expression is critical** (see "Headless prompts" below): NOT `save-buffers-kill-emacs`, and NOT `save-some-buffers` either — it lives in `daemonctl-kill-expression`:

```elisp
(progn
  (setq confirm-kill-processes nil)
  (dolist (buf (buffer-list))
    (with-current-buffer buf
      (when (and buffer-file-name (buffer-modified-p))
        (ignore-errors
          (write-region (point-min) (point-max) buffer-file-name nil 'silent)))))
  (kill-emacs))
```

Removed on purpose: the "Kill which emacs daemon:" second `completing-read` prompt (user hates redundant questions) and the `completion-list-mode-map` binding (was for stock-UI Completions buffer; dead under vertico and pollutes a shared map).

## New-daemon flow

`M-c` → `daemonctl-new-daemon` → if `(minibufferp)`: schedule `daemonctl--new-daemon-at-top`, clear input, exit → timer prompts "New emacs daemon name: ", validates (`[A-Za-z0-9_.-]+`, non-empty, not existing), strips `DISPLAY`/`WAYLAND_DISPLAY`/`GDK_BACKEND`/`XDG_SESSION_TYPE`/`QT_QPA_PLATFORM` from `process-environment` (a pgtk daemon inheriting DISPLAY connects GTK and dies when its first client frame fails), starts `emacs --daemon=NAME`, waits for the socket (`daemonctl--wait-for-daemon`, 15s — returns t/nil now) and, ON SUCCESS, **attaches immediately** (`daemonctl--attach`) — no second completion round: create → type name → frame appears.

## Live line column + live-refreshing minibuffer

The default candidate column shows, per daemon, "what the user is looking at" — first 80 chars of the current line. Design history, three iterations, each fixing the previous one's flaw:

1. **v1 — daemon's `current-buffer`**: WRONG, always `*scratch*` (frame-local display state, see "Reconnect UX"). The column silently read scratch's empty line.
2. **v2 — MRU file buffer** (`seq-find #'buffer-file-name (buffer-list)`): better, but stale in two ways — a user sitting in a dired/magit/terminal buffer (no `buffer-file-name`) shows some OTHER file buffer's line, and editing another window's buffer without switching doesn't move MRU order.
3. **v3 (current) — displayed buffer of the MRU frame**: `(window-buffer (frame-selected-window (car (last (frame-list)))))` — `frame-list` is creation-ordered, so `last` = newest client frame; fallback to the MRU file buffer when frameless. This is exact, including non-file buffers.

**Queries are ASYNCHRONOUS, not `server-eval-at`.** `server-eval-at` is synchronous with NO timeout; worse, calling it from a timer callback made the minibuffer UNKILLABLE: quit signals (C-g, ESC ESC ESC) are deferred until a timer callback returns, so a blocked `server-eval-at` per daemon meant seconds of stuck minibuffer. Current design (`daemonctl--query-lines-async`):

- Per tick (and per answer), spawn one `emacsclient -s SOCK -e '<query>'` per socket via `start-process` — returns immediately, minibuffer never waits on a daemon, C-g always instant.
- One in-flight query per socket (`daemonctl--line-procs` hash table, checked with `process-live-p`) — slow daemon = 1 pending query, never a pile-up.
- Process sentinel: `string-trim` the output buffer → `daemonctl--line-cache` (socket → line, hash table) → kill the process buffer → redraw the open UI → **if the answer CHANGED, immediately fire another query** (back-to-back polling only while the daemon actually moves; idle daemons fall back to the tick). Changed-detection compares against the pre-update cache value.
- `daemonctl--column-current-line` reads ONLY the cache — candidate building never blocks, unknown socket = `""`.
- Sentinel gotcha: `daemonctl--line-procs` is a hash table, so `rassoc` (list-only) errors "Wrong type argument: listp" — resolve socket→proc with a `maphash` scan (`daemonctl--socket-of-proc`). Costed a round-trip.

**Live refresh of the open minibuffer** (`daemonctl-live-refresh`, seconds or nil=off): timer started in the minibuffer setup hook, cancelled on `minibuffer-exit-hook` — no polling outside the prompt. `daemonctl--completion-table` serves `(or daemonctl--live-cands cands)` so the table re-consults the freshest list; redraw = `vertico--exhibit` (vertico) or `minibuffer-completion-help` (stock *Completions*). Selection stays consistent across display-string changes: the socket travels in the `daemonctl--socket` text property, resolved at accept time, not matched by string. Spawn rate: N daemons per tick (3 execs/sec at interval 1 and 3 daemons) — measured harmless; timers + sentinels mean updates arrive sub-second.

**`daemonctl-desktop-autosave` is NOT involved in line freshness** — it only snapshots the desktop FILE to disk; the column is livequeried.

**Known staleness class (v2 era, resolved by v3):** "sometimes one daemon's line is delayed" — was the query running before a buffer switch landed (tick skew) or the MRU-file-buffer heuristic diverging from what's displayed. If staleness reappears with v3, check that ALL watcher instances run the current code (see Debugging: stale-copy trap).

## Attach flow and the "pure-GTK under X Window System" warning

`daemonctl--attach` starts `emacsclient -n -c -s SOCKET` in the background (`call-process-shell-command`, fire-and-forget) with `process-environment` bound to `daemonctl--client-environment`.

**Why the environment matters (RHEL 9.4 / Wayland, Emacs built `--with-pgtk`):** an emacsclient launched from a GTK frame (a key binding, `M-x`) inherits *GTK's* environment, not the session's. GDK is already running on X11 (XWayland), so `gdk_get_display_arg_name` reports the X11 display and `WAYLAND_DISPLAY` is absent (verified via `/proc/PID/environ` of the frame's process: `DISPLAY=:0`, no `WAYLAND_DISPLAY`). The client therefore sends `-display :0 -window-system`; the daemon's `server-create-window-system-frame` → `make-frame-on-display` → `x-create-frame` creates the frame through GDK's **X11** backend, which pops up "You are trying to run Emacs configured with the \"pure-GTK\" interface under the X Window System..." (a GTK message dialog from `x_create_frame`) and degrades selection/keyboard handling. The frame does appear and works, which is why this is easy to misdiagnose as cosmetic.

Fix: `daemonctl--wayland-display` (`WAYLAND_DISPLAY`, falling back to a `wayland-[0-9]+` socket in `XDG_RUNTIME_DIR`) is exported to the client when the inherited environment lacks it; the client then sends `-display wayland-0` and the frame is created natively. `daemonctl-client-env` (alist, nil VALUE unsets) adds further overrides — e.g. `GDK_BACKEND=wayland` — as an escape hatch. `daemonctl--env-set` does the list surgery on `process-environment`.

Note: this cannot be filtered inside Emacs (the dialog comes from GTK at frame creation), and it is not visible to the daemon's own `daemonp`/`pgtk-initialized` state — the trigger is purely the `-display` argument the client sends.

## Reconnect UX: buffer & window restore (frame-local display state)

**The core insight, verified three ways in this package: buffers live in the daemon, but WHAT A FRAME DISPLAYS is frame-local state that dies with the frame.** A daemon's own `current-buffer` stays `*scratch*` forever; desktop restore materializes buffers into the daemon but a fresh emacsclient frame still shows the daemon's `current-buffer`; disconnecting loses the layout. Perspective.el-style "resume where I was" therefore needs explicit re-display on each new client frame:

- **Last buffer** (`daemonctl--select-last-buffer`, installed in daemons from `after-init-hook` via `daemonctl--setup-frame-buffer`): on `server-after-make-frame-hook`, select the daemon's MRU file buffer (first entry of the global `buffer-list` that has `buffer-file-name` and isn't a hidden `" "`-prefixed buffer) into the new frame's window. Selecting a buffer in a client frame moves it up the global MRU list, so this is "last edited". The hook lambda takes `(&optional _frame)` — some Emacs versions call `server-after-make-frame-hook` with NO argument (a required-arg lambda died "Wrong number of arguments ... anonymous-lambda, 0").
- **Window layout** (`daemonctl-restore-window-state`, t): `daemonctl--remember-window-state` snapshots the MRU frame's window tree with `window-state-get` — only if it has ≥2 windows and shows a file buffer (single-window layouts are covered by the last-buffer path). Snapshots: periodic timer (shares `daemonctl-desktop-autosave` interval), `kill-emacs-hook`, AND `run-at-time 0` on `server-after-make-frame-hook` (captures the layout at disconnect time). `daemonctl--restore-window-state` re-applies with `window-state-put` on each new client frame (with `(set 'window-restore-keep-point t)` — another special var, `set` not `let`). Net effect: split → disconnect → reconnect → same split; works like perspective.el but per-daemon and without dependencies.

## Desktop persistence (per-daemon session state)

Each daemon saves/loads its own desktop file: `daemonctl-desktop-dir` (default `~/.emacs.d/daemonctl/`), file `desktop-<server-name>.el` (`daemonctl--desktop-file`). The package creates the dir itself (`make-directory ... t`) — no manual setup.

**Config:** `daemonctl-desktop-restore-on-start` (t), `daemonctl-desktop-autosave` (30 = seconds between buffer-only autosaves via a `run-with-timer`; nil = save only on kill — **the value must be a positive NUMBER or nil, never `t`**: `t` was passed to `run-with-timer` as SECONDS, errored in the daemon's `after-init-hook`, and the daemon died before `server-start` — i.e. "new daemon never comes up". `daemonctl--desktop-setup` now guards with `(numberp ...)` + `(> ... 0)`).

**Save paths:**
- Kill-time: `kill-emacs-hook` → `daemonctl--desktop-save-on-kill` → `daemonctl--desktop-save t` — desktop INCLUDING frameset (`desktop-restore-frames` t): window layouts of all client frames.
- Autosave: `daemonctl--desktop-save nil` — buffers only, no frames (layouts of N concurrent clients don't map onto reconnecting clients anyway; kill-time snapshot is the coherent one).

**`desktop-save` prompts, and a prompt in a daemon kills it.** `desktop-save` asks "Desktop file is more recent than the one loaded.  Save anyway?" whenever the file on disk differs from `desktop-file-modtime` — the modtime of the file THIS session loaded. A daemon killed before its first client frame never ran `daemonctl--desktop-restore`, so `desktop-file-modtime` is nil while the file exists, and the question is asked on EVERY kill: the kill hooks never finish, `kill-emacs` never runs, and the daemon hangs with `emacsclient -e` blocked in `read-from-minibuffer` (confirmed with `eu-stack` — `Fyes_or_no_p` under `run_hook_query_error_with_timeout`). Two more prompts live there: "Error while saving the desktop.  Ignore?" and, when `desktop-save` is `ask`, "Save desktop?" (`desktop-kill` on `kill-emacs-query-functions`).

Fix inside `daemonctl--desktop-save`: `(set 'desktop-file-modtime <mtime of our desktop file>)` first — the file name is per-daemon, so there is no real conflict — and wrap the `desktop-save` call in `cl-letf` binding `yes-or-no-p`/`y-or-n-p` to `(lambda (&rest _) t)`. Verified: a daemon with a stale desktop file and no client frame now saves the desktop and exits (`kill-emacs-hook` fully drained, socket removed, desktop file rewritten).

**Restore:** `daemonctl--desktop-restore`, one-shot, removes itself. Registered on BOTH `after-init-hook` AND `server-after-make-frame-hook` — at after-init time `server-name` is not final (same gotcha as mode-line), so that first attempt usually no-ops (file name wrong); the first client frame attempt uses the real name and succeeds. Deliberately restores WITHOUT frames (`desktop-restore-frames` nil): daemon is frameless at start; buffers/materialized layout land in the first client frame.

**Hard-won desktop.el gotchas (do not regress):**
- `desktop-restore-frames`, `desktop-base-file-name`, `desktop-path`, `desktop-load-locked-desktop` are desktop.el's **special (defvar'd) variables** — they CANNOT be `let`-bound in a `lexical-binding: t` file: Emacs 30 errors "Defining as dynamic an already lexical var" and the save silently dies (hook errors in `kill-emacs-hook` don't abort `kill-emacs`, they vanish into daemon stderr). Bind with `(set 'var value)` instead. This cost a debugging round-trip.
- `desktop-read` does NOT take our file path; it searches `desktop-path` for `desktop-base-file-name`. So: set `(desktop-path (list daemonctl-desktop-dir))` + `desktop-base-file-name` and call `(desktop-read)` with NO arguments. Passing the dir as arg led to silent no-restore ("Checking directory: ..." ×2 in Messages, nothing else).
- **The lock file** `.emacs.desktop.lock` (named by `desktop-base-lock-name`, NOT `<file>.lock` — another guessed-wrong-name round-trip) is created by every `desktop-save` and survives daemon death. It is INERT in our design: `(set 'desktop-load-locked-desktop t)` makes restore load it anyway, and two daemons with the same name are impossible (name == socket). Decision: leave the lock file alone, do not delete it — pure hygiene, zero functional value.
- Restore currently works end-to-end: kill daemon (buffers+frames saved) → start same-name daemon → connect client → "Desktop: N buffers restored".

## Headless prompts = deadlock (general principle)

In a daemon, ANY `y-or-n-p`/`yes-or-no-p` fired from code reached via `emacsclient -e` hangs forever with no frame to answer in (symptom: emacsclient process stuck in `ps aux`, daemon never dies), **and every later `emacsclient` call hangs as well** — the single main loop is parked in `read-from-minibuffer`, so there is no way back in short of `kill -9 PID`. This killed `save-buffers-kill-emacs` (process prompts + save prompts), and it also silently poisons `save-some-buffers`:

**`save-some-buffers` is NOT prompt-free, even with ARG non-nil.** ARG only suppresses the per-buffer "save this buffer?" question; the save itself can still ask:

- "FILE has changed since visited or saved.  Save anyway?" — `basic-save-buffer` when the file changed on disk;
- "Buffer X does not end in newline.  Add one?" — `require-final-newline` = `ask` (or any non-nil, non-`visit` value);
- "File X is write-protected; try to save anyway?", "Directory X does not exist; create?" — `basic-save-buffer-2`;
- "File `X' exists; overwrite?" — buffers with no visited file.

Measured in a fresh `emacs -Q --daemon=NAME` (Emacs 30.2): clean buffer → returns; buffer whose file was touched externally → hangs; `save-buffer` in a non-file buffer → hangs ("File to save in:"). So: `save-some-buffers t` must never be sent over `emacsclient -e`. Save with `write-region` instead (never asks), then call `kill-emacs` (low-level primitive, runs no query hooks: no `kill-emacs-query-functions`, no `confirm-kill-emacs`). That is exactly `daemonctl-kill-expression`.

Note that killing the daemon does NOT make the client return cleanly: `emacsclient -e '(kill-emacs)'` dies with the process, so the output is empty. The caller must not wait for a reply — `start-process` (fire-and-forget) is correct.

Audit every remote-eval expression for prompt-freedom; when in doubt, run it in a throwaway `emacs -Q --daemon` first and wrap the call in `timeout`.

## Mode-line indicator

Shows the current daemon's socket name in red at the END of the global mode line. The supported extension point is `mode-line-misc-info` (part of default `mode-line-format`, sits before `mode-line-end-spaces` — appending AFTER that filler is invisible, hence earlier failures). `daemonctl--update-mode-line` idempotently removes and re-appends `'(:eval (daemonctl--socket-indicator))` with `'append`, gated by `daemonctl-mode-line-indicator`, then `force-mode-line-update` on all frames. Installed from `after-init-hook` via `daemonctl--enable-mode-line`; in daemons re-run from `server-after-make-frame-hook` (socket name isn't final until first client frame).

`daemonctl--socket-indicator`: red (`(:foreground "red")`) `"[NAME] "` propertized with `help-echo`; empty string when not a daemon.

## Debugging

Extensive `(message "daemonctl: ...")` traces throughout: socket dir, dir candidates, daemon names from the process table, candidate widths, "binding" confirmation at minibuffer setup, selection resolution (exact/prefix/empty), kill target and alist, new-daemon name. Debug via `*Messages*` (in a daemon: `emacsclient -s SOCK -e '(with-current-buffer "*Messages*" (substring (buffer-string) -200))'` — this is how desktop restore failures were diagnosed). NOTE: user tests by starting fresh `emacs --daemon=NAME` + `emacsclient`; **never byte-compile the file** — a stale `daemonctl.elc` next to the source once shadowed the .el and caused a long "it doesn't work" detour. Also: remote diagnosis via `emacsclient -s SOCK -e '(expr)'` with `condition-case` wrapping is the primary debugging tool for daemon-state questions (hook membership, variables, forced saves).

**The stale-copy trap (hit TWICE, cost hours each time):** user's init loads daemonctl from TWO sources — `use-package :vc (:url ...github...)` (straight's checkout of the last GitHub push) AND `:load-path "~/daemonctl/"` (the working copy). `use-package` prepends the :vc dir, so fresh daemons load the STALE GitHub snapshot while the file on disk is current. Symptoms are confusing precisely because versions mix: old trace messages ("ps line matched daemon", "socket probes") alongside new behavior. `load-prefer-newer t` does NOT help — it only resolves .el vs .elc in the SAME directory; it cannot reorder `load-path` and never re-loads a running Emacs. Diagnosis: `(locate-library "daemonctl")` + `(symbol-file 'daemonctl--list-socket-paths)` — if it prints a straight/elpa path instead of `~/daemonctl/daemonctl.el`, that's it. Fix: keep ONE source (drop `:vc` for local dev, or push and drop `:load-path`), delete the stale checkout, restart daemons. Tell-tale of current code: no "ps line matched" in logs, and `daemonctl-line` processes flashing in `ps` while the prompt is open.

## History / removed features (context)

- embark actions keymap (`daemonctl-map`, `embark-keymap-alist` registration, `daemonctl-kill-daemon` interactive variant) — removed; minibuffer keys replaced it.
- `daemonctl-category` defcustom still exists and is used for the completion table metadata (marginalia annotation); no embark dispatch anymore.
- `ps aux` scraping in `daemonctl--list-socket-paths` — replaced by `list-system-processes`/`process-attributes` + socket-dir glob (see Core concepts); the old regexp counted `ps` output columns (`\\(?:\\S-+\\s-+\\){10}`), which breaks on other `ps` formats.
- emacs without built-in daemon enumeration: confirmed there is NO list-daemons API in server.el or elsewhere — `server-socket-dir`/`server-auth-dir` (locations), `server-name`/`server-process` (this instance only), `server-eval-at` (talk to a known socket, no discovery), `server-running-p` (unreliable file heuristic), `daemonp` (am I a daemon) — that's the whole surface; hence the socket-dir glob design above.
- Synchronous `server-eval-at` in the live-refresh timer — replaced by async `emacsclient -e` processes (see "Live line column"): timer callbacks defer quit signals, so the old design made the minibuffer unkillable for seconds.
- Word-match over whole `args` for emacs/emacsclient classification — replaced by argv[0]-only check: a daemon NAMED "emacsclient" (`emacs --daemon=emacsclient`) word-matches `\\<emacsclient\\>` in its own name token and was wrongly excluded from the list (user actually ran such a daemon).
- Windows support: NOT implemented; would need `server-auth-dir` dispatch in `daemonctl--socket-dir`, TCP-file (not unix-socket) verification in `daemonctl--socket-p`, and skipping the process-args filter (unreliable `process-attributes` on w32). The glob-first architecture survives conceptually; realistic ceiling is "one daemon, discovered via auth-dir contents".
