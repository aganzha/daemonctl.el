;;; daemonctl.el --- Connect to emacs daemons from Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Aleksey Ganzha

;; Silence daemonctl's own `(message "daemonctl: ...")' traces while
;; a minibuffer is active: they spill into whatever prompt the user
;; is answering (including daemonctl's own prompt) and are pure
;; noise there.  All daemonctl messages still go to *Messages*.

;; Author: Aleksey Ganzha <aganzha@yandex.ru>
;; URL https://github.com/aganzha/daemonctl
;; Version: 0.1.1
;; Package-Requires: ((emacs "30.2"))
;; Keywords: convenience, processes

;; This file is not part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <http://www.gnu.org/licenses/>.

;; Keywords: convenience, processes

;;; Commentary:
;; Provides `daemonctl', which lists running emacs daemons (their
;; server sockets, discovered via `ps aux') and `daemonctl-kill-daemon',
;; which tells the selected daemon to kill itself.  There is no rename
;; action: a daemon name IS its socket name and cannot be renamed.
;;

;;; Code:

(require 'seq)
(require 'cl-lib)

(defgroup daemonctl nil
  "Control emacs daemons from Emacs."
  :group 'convenience)

(defcustom daemonctl-emacsclient "emacsclient"
  "Path to the emacsclient executable used to talk to daemons."
  :type 'string
  :group 'daemonctl)

(defcustom daemonctl-emacs "emacs"
  "Path to the emacs executable used to start new daemons."
  :type 'string
  :group 'daemonctl)

(defcustom daemonctl-prompt "emacs daemon: "
  "Minibuffer prompt."
  :type 'string
  :group 'daemonctl)

(defcustom daemonctl-category 'daemonctl
  "Completion category for `daemonctl' candidates.
Used to dispatch annotators and actions."
  :type 'symbol
  :group 'daemonctl)

(defcustom daemonctl-socket-dir nil
  "Directory holding emacs server sockets.
When nil, it is taken from `server-socket-dir' of the current
instance, falling back to \"${TMPDIR:-/tmp}/emacs$UID\"."
  :type '(choice (const :tag "Derive automatically" nil)
                 (directory :tag "Directory"))
  :group 'daemonctl)

(defcustom daemonctl-frame-undecorated t
  "When non-nil, client frames of this daemon are undecorated.
Added to `default-frame-alist' as (undecorated . VALUE)."
  :type 'boolean
  :group 'daemonctl)

(defcustom daemonctl-frame-fullscreen 'maximized
  "Fullscreen mode for client frames of this daemon.
Added to `default-frame-alist' as (fullscreen . FULLSCREEN).
Nil means do not set it."
  :type '(choice (const :tag "Don't set" nil)
                 (const :tag "Maximized" maximized)
                 (const :tag "Fullboth" fullboth)
                 (const :tag "Fullscreen" fullscreen))
  :group 'daemonctl)

(defcustom daemonctl-frame-alpha-background 1.0
  "Alpha background for client frames of this daemon.
Added to `default-frame-alist' as (alpha-background . VALUE)."
  :type 'number
  :group 'daemonctl)

(defcustom daemonctl-frame-vertical-scroll-bars nil
  "Vertical scrollbars for client frames of this daemon.
Added to `default-frame-alist' as (vertical-scroll-bars . VALUE)."
  :type '(choice (const :tag "No scrollbars" nil)
                 (const :tag "Show scrollbars" t)
                 (const :tag "Left" left)
                 (const :tag "Right" right))
  :group 'daemonctl)

(defun daemonctl--apply-frame-params ()
  "Apply `daemonctl-frame-*' defaults to `default-frame-alist'.
Only effective in a daemon: frames are created there, on the
side, when `emacsclient -c' connects."
  (when (daemonp)
    (add-to-list 'default-frame-alist
                 (cons 'undecorated daemonctl-frame-undecorated))
    (when daemonctl-frame-fullscreen
      (add-to-list 'default-frame-alist
                   (cons 'fullscreen daemonctl-frame-fullscreen)))
    (add-to-list 'default-frame-alist
                 (cons 'vertical-scroll-bars
                       daemonctl-frame-vertical-scroll-bars))
    (when daemonctl-frame-alpha-background
      (add-to-list 'default-frame-alist
                   (cons 'alpha-background daemonctl-frame-alpha-background)))))

(defcustom daemonctl-desktop-dir
  (expand-file-name "daemonctl" user-emacs-directory)
  "Directory holding per-daemon desktop files.
Created on demand.  Each daemon stores its state in
\"desktop-<socket-name>.el\" inside this directory."
  :type 'directory
  :group 'daemonctl)

(defcustom daemonctl-desktop-restore-on-start t
  "When non-nil, a daemon automatically restores its desktop file at start."
  :type 'boolean
  :group 'daemonctl)

(defcustom daemonctl-desktop-autosave 30
  "Seconds between periodic desktop saves in a daemon, or nil.
When nil, the desktop file is saved only when the daemon is
killed.  Autosave saves buffer state only, without window
layouts; the kill-time save includes frames.  The value must be
an integer (seconds) or nil -- use nil, not t, to disable."
  :type '(choice (const :tag "Save only on kill" nil)
                 (integer :tag "Seconds between saves"))
  :group 'daemonctl)

(defvar daemonctl--desktop-timer nil
  "Autosave timer of this daemon, or nil.")

(defun daemonctl--desktop-name ()
  "Return the daemon name used for the desktop file."
  (or (bound-and-true-p server-name) "server"))

(defun daemonctl--desktop-file ()
  "Return the desktop file path of this daemon."
  (expand-file-name
   (format "desktop-%s.el" (daemonctl--desktop-name))
   daemonctl-desktop-dir))

(defun daemonctl--desktop-save (frames)
  "Save this daemon's desktop file.  FRAMES means include window layouts."
  (when (daemonp)
    (make-directory daemonctl-desktop-dir t)
    (require 'desktop)
    ;; desktop-restore-frames and desktop-base-file-name are global
    ;; special variables: they CANNOT be `let'-bound in a
    ;; lexical-binding file ("Defining as dynamic an already lexical
    ;; var"); bind them with `set' instead.
    (set 'desktop-restore-frames frames)
    (set 'desktop-base-file-name
         (file-name-nondirectory (daemonctl--desktop-file)))
    ;; `desktop-save' asks "Desktop file is more recent than the one
    ;; loaded.  Save anyway?" whenever the file on disk differs from
    ;; the one THIS session loaded.  A daemon killed before its first
    ;; client frame never ran `daemonctl--desktop-restore', so
    ;; `desktop-file-modtime' is nil while the file exists -- the
    ;; question is then asked EVERY time and, having no frame, it
    ;; deadlocks the daemon (kill-emacs never runs).  Our file name is
    ;; per-daemon (name == socket), so there is no real conflict:
    ;; adopt the on-disk state as ours and answer any other prompt
    ;; with "yes" ("Error while saving the desktop.  Ignore?").
    (set 'desktop-file-modtime
         (file-attribute-modification-time
          (file-attributes (daemonctl--desktop-file))))
    (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t))
              ((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
      (desktop-save daemonctl-desktop-dir))))

(defun daemonctl--desktop-autosave ()
  "Periodic desktop save: buffers only, no frames."
  (daemonctl--desktop-save nil))

(defun daemonctl--desktop-restore ()
  "Restore this daemon's desktop file, once.
Deferred to the first client frame: at `after-init-hook' time
`server-name' is not yet final (same gotcha as the mode-line
indicator), so the per-daemon file name would be wrong."
  (remove-hook 'server-after-make-frame-hook #'daemonctl--desktop-restore)
  (let ((file (daemonctl--desktop-file)))
    (when (file-exists-p file)
      ;; Special vars: bind with `set' (no lexical `let').
      ;; NOTE: `desktop-read' searches `desktop-path' for
      ;; `desktop-base-file-name'.  Point `desktop-path' at our dir
      ;; and call it without arguments.  Load even if locked: the
      ;; lock is our own daemon's corpse.
      (set 'desktop-restore-frames nil)
      (set 'desktop-base-file-name (file-name-nondirectory file))
      (set 'desktop-path (list daemonctl-desktop-dir))
      (set 'desktop-load-locked-desktop t)
      (desktop-read))))

(defun daemonctl--desktop-setup ()
  "Install desktop saving/restoring for this daemon."
  (remove-hook 'after-init-hook #'daemonctl--desktop-setup)
  (when (daemonp)
    (add-hook 'server-after-make-frame-hook #'daemonctl--desktop-restore)
    (when daemonctl-desktop-restore-on-start
      (add-hook 'after-init-hook #'daemonctl--desktop-restore))
    (add-hook 'kill-emacs-hook #'daemonctl--desktop-save-on-kill)
    (when (and (numberp daemonctl-desktop-autosave)
               (> daemonctl-desktop-autosave 0))
      (setq daemonctl--desktop-timer
            (run-with-timer daemonctl-desktop-autosave
                            daemonctl-desktop-autosave
                            #'daemonctl--desktop-autosave)))))

(defun daemonctl--desktop-save-on-kill ()
  "Final desktop save on kill, including window layouts."
  (daemonctl--desktop-save t))

(add-hook 'after-init-hook #'daemonctl--desktop-setup)

(defun daemonctl--select-last-buffer ()
  "In a new client frame, show the daemon's most recent file buffer.
`desktop-read' restores buffers but the daemon's `current-buffer'
stays *scratch*, and a fresh emacsclient frame shows exactly that
-- buffer lists are global, but what a frame DISPLAYS is
frame-local state that dies with the frame.  Pick the topmost
live file buffer from `buffer-list' (MRU order) and select it."
  (let ((buf (seq-find
              (lambda (b)
                (and (buffer-file-name b)
                     (not (string-prefix-p " " (buffer-name b)))))
              (buffer-list))))
    (when buf
      (set-window-buffer nil buf))))

(defun daemonctl--setup-frame-buffer ()
  "Install `daemonctl--select-last-buffer' in this daemon."
  (when (daemonp)
    ;; optional arg: `server-after-make-frame-hook' is documented to
    ;; receive the new frame, but some versions call it with none;
    ;; either way the hook runs with the new frame selected.
    (add-hook 'server-after-make-frame-hook
              (lambda (&optional _frame)
                (daemonctl--select-last-buffer)))))

(add-hook 'after-init-hook #'daemonctl--setup-frame-buffer)

(defcustom daemonctl-restore-window-state t
  "When non-nil, new client frames re-create the daemon's last window layout.
The selected frame's window tree is snapshotted periodically (with
`window-state-get', same mechanism as `winner-mode' uses) and reapplied
to every new emacsclient frame with `window-state-put'."
  :type 'boolean
  :group 'daemonctl)

(defvar daemonctl--window-state nil
  "Snapshot of the daemon's last non-trivial window layout, or nil.
Captured by `daemonctl--remember-window-state' from the timer/kill
hooks; restored into new client frames by
`daemonctl--restore-window-state'.")

(defun daemonctl--remember-window-state ()
  "Snapshot the current frame's window tree for later restore.
Only frames showing at least one file buffer are remembered, and
only layouts with more than one window -- a single-window layout
is handled by `daemonctl--select-last-buffer' anyway."
  (when (daemonp)
    (let ((frame
           ;; MRU frame that actually displays something real
           (seq-find
            (lambda (f)
              (seq-some
               (lambda (w) (buffer-file-name (window-buffer w)))
               (window-list f)))
            (frame-list))))
      (when frame
        (with-selected-frame frame
          (when (> (length (window-list)) 1)
            (setq daemonctl--window-state
                  (window-state-get (frame-root-window)))))))))

(defun daemonctl--restore-window-state ()
  "Re-apply the snapshotted window layout to the new client frame.
See `daemonctl-restore-window-state'."
  (when (and daemonctl-restore-window-state daemonctl--window-state)
    ;; without this, hidden buffers in the layout (dead buffers from
    ;; an earlier restore) abort `window-state-put'
    (set 'window-restore-keep-point t)
    (ignore-errors
      (window-state-put daemonctl--window-state))))

(defun daemonctl--setup-window-state ()
  "Install window-state remembering/restoring in this daemon."
  (remove-hook 'after-init-hook #'daemonctl--setup-window-state)
  (when (daemonp)
    (add-hook 'server-after-make-frame-hook
              #'daemonctl--restore-window-state)
    (add-hook 'kill-emacs-hook #'daemonctl--remember-window-state)
    (add-hook 'server-after-make-frame-hook
              (lambda (&optional _frame)
                ;; remember the layout of the frame being disconnected
                (run-at-time 0 nil #'daemonctl--remember-window-state))))
  ;; periodic snapshot (shares the desktop autosave interval; a layout
  ;; change is picked up on the next save)
  (when (and (daemonp) (numberp daemonctl-desktop-autosave)
             (> daemonctl-desktop-autosave 0))
    (setq daemonctl--window-state-timer
          (run-with-timer daemonctl-desktop-autosave
                          daemonctl-desktop-autosave
                          #'daemonctl--remember-window-state))))

(defvar daemonctl--window-state-timer nil
  "Autosave timer for window-state snapshots, or nil.")

(add-hook 'after-init-hook #'daemonctl--setup-window-state)

(daemonctl--apply-frame-params)

(defun daemonctl--socket-indicator ()
  "Mode-line element showing this instance's server socket, or \"\"."
  (if (daemonp)
      (propertize
       (format "[%s] " (or (bound-and-true-p server-name) "unknown"))
       'face '(:foreground "red")
       'help-echo "emacsclient server socket")
    ""))

(defcustom daemonctl-mode-line-indicator t
  "Whether to show the server socket name in the mode line."
  :type 'boolean
  :group 'daemonctl)

(defun daemonctl--update-mode-line ()
  "Put the socket indicator at the end of the global mode line."
  (setq-default mode-line-misc-info
                (delete '(:eval (daemonctl--socket-indicator))
                        (default-value 'mode-line-misc-info)))
  (when daemonctl-mode-line-indicator
    (add-to-list 'mode-line-misc-info
                 '(:eval (daemonctl--socket-indicator))
                 'append))
  (dolist (f (frame-list))
    (force-mode-line-update t)))

(defun daemonctl--enable-mode-line ()
  "Install the mode-line hook once the server may be running."
  (remove-hook 'after-init-hook #'daemonctl--enable-mode-line)
  (if (daemonp)
      (add-hook 'server-after-make-frame-hook
                #'daemonctl--update-mode-line)
    (daemonctl--update-mode-line)))

(add-hook 'after-init-hook #'daemonctl--enable-mode-line)

(defvar daemonctl--alist nil
  "Alist of (display-string . socket-path).")

(defcustom daemonctl-debug nil
  "When non-nil, trace daemonctl's refresh pipeline to stderr.
Output goes through `external-debugging-output' -- i.e. to the
terminal (or file, `emacs 2> daemonctl.log') -- NOT to *Messages*:
the interesting events (sentinels, timer ticks) fire while the
minibuffer is open, where echo-area messages are dropped.  Off by
default: the trace fires many times per second while a prompt is
open.  This is how the live-refresh hang was diagnosed -- see
ARCHITECTURE.md, \"The live-refresh hang\".")

(defvar daemonctl--debug-depth 0
  "Current synchronous nesting depth of traced daemonctl calls.
Line d0 = event-loop level (timer tick, sentinel); d1+ means a
synchronous re-entry happened INSIDE that call -- exactly the
shape that hangs the session.")

(defun daemonctl--dlog (fmt &rest args)
  "Trace to stderr (via `external-debugging-output') when `daemonctl-debug'.
Each line carries an absolute timestamp and the current
`daemonctl--debug-depth', so a synchronous nest is visible as
d1/d2/... lines sandwiched between the d0 lines of the caller."
  (when daemonctl-debug
    (princ (format "%.3f d%d daemonctl: %s\n"
                   (float-time)
                   daemonctl--debug-depth
                   (apply #'format fmt args))
           #'external-debugging-output)))

(defun daemonctl--message (format &rest args)
  "Like `message', but silent while a minibuffer window is active.
daemonctl's debug traces spam the echo area and are lost anyway
while a prompt (including daemonctl's own) sits in the
minibuffer -- there they are pure noise, so they are dropped.
Outside of a minibuffer the message goes through as usual and
lands in *Messages*.  With `daemonctl-debug' every trace ALSO
goes to stderr via `daemonctl--dlog' (echo-area suppression does
not apply there -- that channel is the only way to observe the
pipeline while a prompt is open)."
  (when daemonctl-debug
    (apply #'daemonctl--dlog format args))
  (unless (active-minibuffer-window)
    (apply #'message format args)))

(defun daemonctl--socket-p (file)
  "Return non-nil if FILE is a socket.
Uses `file-socket-p' when available, falls back to inspecting
the mode string of `file-attributes' (sockets start with `s')."
  (cond
   ((fboundp 'file-socket-p) (file-socket-p file))
   (t (let ((attrs (file-attributes file)))
        (and attrs
             (stringp (nth 8 attrs))
             (> (length (nth 8 attrs)) 0)
             (eq (aref (nth 8 attrs) 0) ?s))))))

(defun daemonctl--socket-type (file)
  "Describe what FILE looks like, for debugging."
  (let ((attrs (file-attributes file)))
    (cond
     ((null attrs) "missing")
     ((and (fboundp 'file-socket-p) (file-socket-p file)) "socket")
     ((stringp (nth 8 attrs))
      (format "mode=%S first-char=%c" (nth 8 attrs) (aref (nth 8 attrs) 0)))
     (t "symlink?"))))

(defun daemonctl--socket-dir ()
  "Return the directory holding emacs server sockets."
  (or daemonctl-socket-dir
      (expand-file-name
       "emacs"
       (or (getenv "XDG_RUNTIME_DIR")
           (expand-file-name
            (format "emacs%d" (user-uid))
            (or (getenv "TMPDIR") "/tmp"))))))

(defun daemonctl--current-socket ()
  "Socket path of the daemon this Emacs instance serves, or nil."
  (when (and (bound-and-true-p server-process)
             (process-live-p server-process)
             (boundp 'server-name))
    (expand-file-name server-name (daemonctl--socket-dir))))

(defun daemonctl--socket-name-regexp ()
  "Regexp matching valid `server-name' values.
Mirrors the charset accepted by server.el for socket file names."
  "[[:alnum:]_.-]+")

(defun daemonctl--socket-live-p (file)
  "Return non-nil if the server socket FILE is actually listening.
A socket FILE left over from a crashed daemon (a \"stale\" socket)
still passes `daemonctl--socket-p' -- the file exists and is of
socket type -- but nothing ACCEPTS connections on it.  connect()
to a stale unix socket fails immediately (ECONNREFUSED); a live
server accepts instantly.  This is a local, kernel-level probe:
no subprocess, no eval, microseconds, and unlike the process-table
narrowing (`daemonctl--daemon-names') it works even on platforms
where `list-system-processes' does not expose command-line args.
A successful probe connection is closed right away."
  (and (daemonctl--socket-p file)
       (condition-case nil
           (let ((proc (make-network-process
                        :name "daemonctl-probe"
                        :buffer nil
                        :family 'local
                        :service file
                        :no-query t)))
             ;; connect succeeded: a live server is listening
             (delete-process proc)
             t)
         (error nil))))


(defun daemonctl--daemon-names ()
  "Return daemon socket names seen in the process table.
Uses built-in `list-system-processes'/`process-attributes' instead
of shelling out to `ps'.  Only processes whose PROGRAM (argv[0])
is an emacs binary count.  The emacs/emacsclient test is done on
the first argument token ONLY -- a word-match over the whole args
string wrongly excludes a daemon NAMED \"emacsclient\"
(`emacs --daemon=emacsclient': the word `emacsclient' appears in
its own daemon-name token).  The plain `--daemon' form maps to the
default name `server'.  May be empty when the platform does not
expose process arguments (then socket discovery falls back to the
socket directory alone)."
  (let ((names nil))
    (dolist (pid (list-system-processes))
      (let ((args (alist-get 'args (process-attributes pid))))
        (when (and args
                   ;; argv[0] is the program; daemon names never
                   ;; contain whitespace, so token 1 is reliable
                   (string-match "\\`\\([^ \t]+\\)" args)
                   (string-match-p
                    "\\`[^/]*\\<emacs\\>\\(?:\\.exe\\)?\\'"
                    (match-string 1 args))
                   (not (string-match-p
                         "\\`[^/]*\\<emacsclient\\>\\(?:\\.exe\\)?\\'"
                         (match-string 1 args)))
                   (string-match
                    (concat "--daemon\\(?:=\\|\\s-+\\)\\("
                            (daemonctl--socket-name-regexp)
                            "\\)\\|--daemon\\s-*\\'")
                    args))
          (push (or (match-string 1 args) "server") names))))
    (delete-dups names)))

(defun daemonctl--list-socket-paths ()
  "Return a list of socket paths of all running emacs daemons.
May be empty when no daemon is running.

The socket directory (`daemonctl--socket-dir', derived from
`server-socket-dir'/`server-auth-dir') is globbed for plausible
socket names as the source of truth; every entry is verified with
`daemonctl--socket-live-p', which drops stale sockets (socket
files left behind by crashed daemons: the file is of socket type,
but nothing listens on it) by CONNECTING to each candidate -- the
only liveness test that cannot lie.  When the process table is
readable (`list-system-processes'), the glob is further narrowed
to names for which a running `emacs --daemon' process was seen;
on platforms without process args the (live-verified) glob is
used as-is."
  (let* ((dir (daemonctl--socket-dir))
         (candidates
          (and (file-directory-p dir)
               (seq-filter
                (lambda (f)
                  (and (string-match-p
                        (concat "\\`" (daemonctl--socket-name-regexp) "\\'") f)
                       (daemonctl--socket-live-p (expand-file-name f dir))))
                (directory-files dir))))
         (daemons (daemonctl--daemon-names))
         (names (if daemons
                    (seq-filter (lambda (n) (member n daemons)) candidates)
                  candidates)))
    (daemonctl--message "daemonctl: socket dir = %S; dir candidates = %S; daemons from ps = %S"
             dir candidates daemons)
    (mapcar (lambda (name) (expand-file-name name dir)) names)))

(defun daemonctl--list-sockets ()
  "Return a list of daemon socket names (no directory part)."
  (mapcar #'file-name-nondirectory (daemonctl--list-socket-paths)))

(defcustom daemonctl-candidate-columns
  (list #'daemonctl--column-current-line)
  "Extra columns shown next to each daemon in the `daemonctl' list.
A list of functions, each called with one argument, the daemon's
socket path, and returning a string (or nil to skip).  The
strings are appended to the candidate's display text, separated
by two spaces, aligned in columns across all candidates."
  :type '(repeat function)
  :group 'daemonctl)

(defun daemonctl-server-status ()
  "Server side (runs IN the daemon): status payload for the list column.
Returns (BUFFER-NAME . (LINE-NO . CURRENT-LINE)): the name of
the buffer displayed in the daemon's newest client frame, the
number of its current line, and the first 80 chars of that line.

The query itself is ALWAYS just one call of this function
(`daemonctl--line-query-string'); the wire protocol is frozen
here.  The form travels as its PRINTED REPRESENTATION over
`emacsclient -e' and is `read' back by the caller, so any
self-printing Lisp object works: extend THIS function's return
value freely and do any formatting on the CALLER side -- the
query string never changes.

v3 lookup rationale: the daemon's own `current-buffer' is NOT
what a client frame showed (frame-local state that dies with the
frame), and the v2 MRU file-buffer heuristic went stale whenever
the user edited in a window whose buffer was not at the front of
`buffer-list', or sat in a non-file buffer (magit/dired/shell)
-- then some OTHER file buffer's line was shown and user edits
never appeared.
GOTCHA: a daemon ALWAYS has a hidden initial frame (it survives
forever and shows *scratch*), so a bare (car (last
(frame-list))) returns \"\" after the last client disconnects --
filter to frames with a `client' parameter (made by
emacsclient), take the newest of those, and reject hidden
\" \"-prefixed buffers; fall back to the MRU file buffer when the
daemon is frameless (between clients)."
  (let* ((client-frames
          (seq-filter (lambda (f) (frame-parameter f 'client))
                      (frame-list)))
         (frame (car (last client-frames)))
         (frame-buf (and frame
                         (window-buffer (frame-selected-window frame))))
         (buf (if (and frame-buf
                       (not (string-prefix-p " " (buffer-name frame-buf))))
                  frame-buf
                (or (seq-find
                     (lambda (b)
                       (and (buffer-file-name b)
                            (not (string-prefix-p " " (buffer-name b)))))
                     (buffer-list))
                    (current-buffer)))))
    (with-current-buffer buf
      (cons (buffer-name)
            (cons (line-number-at-pos (point))
                  (buffer-substring-no-properties
                   (line-beginning-position)
                   (min (line-end-position) (+ (line-beginning-position) 80))))))))

(defconst daemonctl--line-query-string
  "(daemonctl-server-status)"
  "Frozen wire protocol: every line query is exactly this one
function call over `emacsclient -e'.  Requires the daemon to have
daemonctl.el loaded -- an explicit invariant of this package
(daemons are created by `daemonctl-new-daemon' with the user's
init, and `daemonctl--setup-frame-buffer'/kill hooks assume it
too).  If a queried daemon lacks the function (foreign daemon),
the query fails, the sentinel drops the cache entry and the
column is empty -- same graceful degradation as before.

Earlier revisions sent a hand-printed copy of the whole query
sexp (`daemonctl--current-line-query-string'), which had to be
kept in sync with the readable form by hand -- removed.  Never
reintroduce an embedded Lisp-in-string: extend
`daemonctl-server-status' instead.")

(defvar daemonctl--line-cache (make-hash-table :test 'equal)
  "Socket path -> last known (BUFFER-NAME . (LINE-NO . LINE)) payload.
Filled asynchronously by `daemonctl--query-lines-async' (which
`read's the printed Lisp form back); consumed by
`daemonctl--column-current-line', so candidate building NEVER
blocks on a daemon round-trip.  Anything that fails to `read' or
doesn't match the (string . (integer . string)) shape (a bare
line string or (string . string) from an older daemon, an
emacsclient error, ...) is dropped, not cached.")

(defvar daemonctl--line-procs (make-hash-table :test 'equal)
  "Socket path -> live `emacsclient -e' query process, or nil.
At most one in-flight query per socket.")

(defun daemonctl--socket-of-proc (proc)
  "Return the socket path whose query process is PROC, or nil.
`daemonctl--line-procs' is a hash table, so `rassoc' is useless
here (rassoc is list-only) -- scan instead."
  (let ((found nil))
    (maphash (lambda (socket p)
               (when (eq p proc)
                 (setq found socket)))
             daemonctl--line-procs)
    found))

(defun daemonctl--query-lines-async ()
  "Fire one non-blocking current-line query per known daemon socket.
Results land in `daemonctl--line-cache' via the process sentinel,
which also redraws the open completion UI.  Replaces the old
synchronous `server-eval-at'-per-refresh design: C-g cannot
interrupt a timer callback (quit is deferred until it returns), so
a blocked `server-eval-at' inside the timer left the minibuffer
unkillable for seconds.  With async queries the minibuffer never
waits on a daemon and C-g / ESC ESC ESC always work instantly."
  (daemonctl--dlog "query-lines-async: begin")
  (dolist (socket (daemonctl--cached-socket-paths))
    (let ((live (gethash socket daemonctl--line-procs)))
      (if (and live (process-live-p live))
          (daemonctl--dlog "  %s: query already in flight" socket)
        (daemonctl--dlog "  %s: spawning query" socket)
        (let* ((buf (generate-new-buffer " *daemonctl-line*"))
               (proc (start-process "daemonctl-line" buf
                                    daemonctl-emacsclient
                                    ;; -a false: NEVER fall back to spawning an
                                    ;; alternate editor.  On a stale socket (left
                                    ;; over from a crashed daemon) a plain
                                    ;; `emacsclient -s' tries to start a new Emacs
                                    ;; and blocks forever -- the sentinel never
                                    ;; fires and the whole prompt hangs.
                                    "-a" "false"
                                    "-s" socket "-e"
                                    daemonctl--line-query-string)))
          (puthash socket proc daemonctl--line-procs)
          (set-process-sentinel
           proc
           ;; GOTCHA: process sentinels can fire TWO ways: from the
           ;; command loop (true event-loop level, depth 0) OR nested
           ;; while daemonctl code is already on the stack (inside
           ;; vertico--exhibit, which pumps events during redisplay).
           ;; The sentinel must NOT reset `daemonctl--debug-depth':
           ;; doing that clobbers the outer redraw's depth and
           ;; permanently disables the re-entrancy guard in
           ;; `daemonctl--redraw' -- that was the live-refresh hang
           ;; (2026-12-27 session).  Just log the CURRENT depth: the
           ;; redraw guard sees depth > 0 for nested sentinels and
           ;; drops their redraw (the next tick repaints anyway).
           (lambda (proc _event)
             (daemonctl--dlog "sentinel: fired for %S exit=%s"
                              proc (process-exit-status proc))
             (let* ((socket (daemonctl--socket-of-proc proc))
                    (text (and (buffer-live-p (process-buffer proc))
                               (with-current-buffer (process-buffer proc)
                                 (string-trim (buffer-string))))))
               (when socket
                 (remhash socket daemonctl--line-procs)
                 ;; cache the answer only when the query actually
                 ;; SUCCEEDED: on failure (stale socket) the output
                 ;; buffer holds an emacsclient error message, and the
                 ;; exit status is non-zero -- drop any cached entry
                 ;; instead of poisoning the column with it.
                 ;; The payload is the printed representation of the
                 ;; server's Lisp form (BUFFER-NAME . (LINE-NO .
                 ;; CURRENT-LINE)); `read' it back.  Garbage (or an
                 ;; older daemon's bare line string / (string .
                 ;; string) pair) fails the shape test and is dropped.
                 (if (and (zerop (process-exit-status proc)) text)
                     (condition-case nil
                         (let ((payload (read text)))
                           (if (and (consp payload)
                                    (stringp (car payload))
                                    (consp (cdr payload))
                                    (integerp (cadr payload))
                                    (stringp (cddr payload)))
                               (puthash socket payload daemonctl--line-cache)
                             (remhash socket daemonctl--line-cache)))
                       (error (remhash socket daemonctl--line-cache)))
                   (remhash socket daemonctl--line-cache)))
               (when (buffer-live-p (process-buffer proc))
                 (kill-buffer (process-buffer proc)))
               ;; fresh answer arrived -> redraw the open list.  DO
               ;; NOT re-fire a query from the sentinel: sentinel ->
               ;; live-refresh -> query-lines-async -> spawn -> fast
               ;; answer -> sentinel ... nests synchronously and blows
               ;; "Lisp nesting exceeds max-lisp-eval-depth" (and, for
               ;; instant-failing queries, is an infinite hot loop).
               ;; The live-refresh TIMER re-queries every tick; the
               ;; sentinel only publishes the answer and redraws.
               ;; GOTCHA: `minibufferp' tests the CURRENT buffer, which
               ;; in a sentinel is never the minibuffer -- use
               ;; `active-minibuffer-window' to detect the open prompt.
               (daemonctl--dlog "sentinel: publish+redraw %s" (or socket "?"))
               (when (and (active-minibuffer-window)
                          (zerop daemonctl--debug-depth))
                 (daemonctl--redraw))))))))))

(cl-defun daemonctl--redraw ()
  "Rebuild the candidate list from the line cache and redraw the UI.
No daemon I/O here -- safe to call from process sentinels.  The
UI update runs with the minibuffer current: `vertico--exhibit'
(and completion machinery generally) acts on the current buffer,
and from a sentinel/timer the current buffer is arbitrary."
  ;; SYNC-GUARD: one redraw at a time, event-loop level only.  A
  ;; re-entrant call (a sentinel firing inside vertico--exhibit's
  ;; event pumping, a hook, a re-entrant tick) is DROPPED: the next
  ;; tick / sentinel repaints with fresh data anyway.  DO NOT reset
  ;; `daemonctl--debug-depth' anywhere else (sentinels used to zero
  ;; it -- that disabled this guard and caused the live-refresh hang:
  ;; depth is maintained ONLY by the unwind-protected inc/dec below).
  (when (> daemonctl--debug-depth 0)
    (daemonctl--dlog "redraw: RE-ENTRANT call dropped (depth=%d)"
                     daemonctl--debug-depth)
    (cl-return-from daemonctl--redraw))
  (daemonctl--dlog "redraw: begin (%d cached lines)"
                   (hash-table-count daemonctl--line-cache))
  (setq daemonctl--alist (daemonctl--daemons)
        daemonctl--live-cands (mapcar #'car daemonctl--alist))
  (when-let ((mb (active-minibuffer-window)))
    (with-current-buffer (window-buffer mb)
      (cond
       ((fboundp 'vertico--exhibit)
        ;; GOTCHA: vertico CACHES the candidate list.  `vertico--exhibit'
        ;; re-renders, but only RE-QUERIES the completion table when the
        ;; minibuffer INPUT changed; with a frozen input the display
        ;; keeps the stale candidates forever -- the cache gets fresh
        ;; answers but the list never repaints (this is exactly the
        ;; "first open stale, second open correct" bug: the next
        ;; `daemonctl' call rebuilds from the now-fresh cache).
        ;; Reset `vertico--input' to force a full recompute, then
        ;; restore the highlighted candidate if it still exists.
        ;;
        ;; GOTCHA #2 (with vertico-count < candidate count): vertico
        ;; renders only a WINDOW of the candidate list and tracks the
        ;; visible range in `vertico--start'.  A full recompute with
        ;; changed display strings (live-refresh, once per tick)
        ;; resets that window to the top -- yanking the user's
        ;; scrolled viewport once per second.  So: remember
        ;; `vertico--start' across the recompute and re-apply it,
        ;; clamped so it can't point past the (possibly shrunken)
        ;; candidate list.  If the highlighted candidate fell outside
        ;; the restored viewport, vertico re-scrolls around it anyway
        ;; (its own display logic follows `vertico--index').
        ;;
        ;; SYNC-NOTE: `vertico--exhibit' calls the completion table,
        ;; which is `daemonctl--completion-table' -- DAEMONCTL CODE.
        ;; Anything re-entrant here (a sentinel firing under exhibit's
        ;; sit-for, a hook) hits the re-entrancy guard above and is
        ;; dropped instead of recursing.
        (ignore-errors
          (setq daemonctl--debug-depth (1+ daemonctl--debug-depth))
          (let* ((selected (and (fboundp 'vertico--candidate)
                                (ignore-errors (vertico--candidate))))
                 ;; visible window start BEFORE the recompute
                 (start (and (boundp 'vertico--start)
                             (numberp vertico--start)
                             vertico--start)))
            (unwind-protect
                (progn
                  (setq vertico--input nil)
                  (vertico--exhibit)
                  (when (and selected (boundp 'vertico--candidates))
                    (let ((pos (seq-position vertico--candidates selected)))
                      (when pos
                        (setq vertico--index pos)
                        (when start
                          (setq vertico--start
                                (min (max 0 start)
                                     (max 0 (- (length vertico--candidates)
                                               (or (bound-and-true-p vertico-count) 1))))))
                        (vertico--exhibit)))))
              (setq daemonctl--debug-depth
                    (1- daemonctl--debug-depth))))))
       ((get-buffer-window "*Completions*" t)
        ;; stock UI: re-render the *Completions* buffer in place
        (ignore-errors (minibuffer-completion-help)))))))

(defcustom daemonctl-line-buffer-name-width 12
  "Width of the buffer-name segment of the current-line column.
The buffer name is padded/truncated to this width.  Raise it if
you use long buffer names."
  :type 'natnum
  :group 'daemonctl)

(defcustom daemonctl-line-number-width 12
  "Width of the line-number segment of the current-line column.
The segment is the text \"lineno: NNNN\" padded to this width."
  :type 'natnum
  :group 'daemonctl)

(defcustom daemonctl-line-text-width 80
  "Width of the line-text segment of the current-line column.
The current line is padded/truncated to this width."
  :type 'natnum
  :group 'daemonctl)

(defcustom daemonctl-socket-name-width 12
  "Width of the daemon-name segment of each candidate row."
  :type 'natnum
  :group 'daemonctl)

(defun daemonctl--column-current-line (socket)
  "Cached buffer name + line number + current line of daemon SOCKET.
Returns one fixed-width row: buffer name padded to
`daemonctl-line-buffer-name-width' (propertized
`font-lock-keyword-face'), then the \"lineno: NNNN\" segment
padded to `daemonctl-line-number-width', then the line text
padded to `daemonctl-line-text-width'.  Updated asynchronously by
`daemonctl--query-lines-async'; reads only the cache, never
blocks.  Unknown socket (no answer yet) yields nil and the
whole column is skipped."
  (let ((entry (gethash socket daemonctl--line-cache)))
    (when (and (consp entry)
               (stringp (car entry))
               (consp (cdr entry)))
      (concat
       ;; segment 1: buffer name
       (propertize
        (truncate-string-to-width (car entry)
                                  daemonctl-line-buffer-name-width 0 ?\s)
        'face 'font-lock-keyword-face)
       " "
       ;; segment 2: line number, e.g. "lineno: 42   "
       (truncate-string-to-width
        (format "lineno: %d" (cadr entry))
        daemonctl-line-number-width 0 ?\s)
       " "
       ;; segment 3: the line text itself
       (truncate-string-to-width (cddr entry)
                                 daemonctl-line-text-width 0 ?\s)))))

(defun daemonctl--column-widths (sockets)
  "Return per-column max widths for SOCKETS' `daemonctl-candidate-columns'."
  (let ((widths (make-vector (length daemonctl-candidate-columns) 0)))
    (dolist (socket sockets)
      (let ((i 0))
        (dolist (fn daemonctl-candidate-columns)
          (let* ((s (or (ignore-errors (funcall fn socket)) ""))
                 (w (length s)))
            (when (> w (aref widths i)) (aset widths i w)))
          (setq i (1+ i)))))
    (append widths nil)))

(defun daemonctl--format-daemon-candidate (socket widths)
  "Return the display string for daemon SOCKET, aligned to WIDTHS.
The socket (daemon) name is the first fixed-width segment,
padded to `daemonctl-socket-name-width'; the extra column values
follow, two spaces apart."
  (let ((parts nil) (i 0))
    (dolist (fn daemonctl-candidate-columns)
      (let ((s (or (ignore-errors (funcall fn socket)) "")))
        (push (truncate-string-to-width
               s (nth i widths) 0 ?\s)
              parts))
      (setq i (1+ i)))
    (when parts
      (setq parts (nreverse parts)))
    (propertize
     (concat
      ;; fixed-width daemon-name segment
      (truncate-string-to-width (file-name-nondirectory socket)
                                daemonctl-socket-name-width 0 ?\s)
      (mapconcat (lambda (s) (concat "  " s)) parts ""))
     'daemonctl--socket socket)))

(defun daemonctl--daemons ()
  "Return an alist of (display-string . socket-path) for running daemons.
All daemons are listed, including the one the current instance is
a client of.  The display string is the daemon name plus the
extra columns of `daemonctl-candidate-columns' (if any)."
  (let* ((sockets (daemonctl--cached-socket-paths))
         (widths (daemonctl--column-widths sockets)))
    (daemonctl--message "daemonctl: daemons=%S columns=%S widths=%S"
             (mapcar #'file-name-nondirectory sockets)
             (length daemonctl-candidate-columns)
             widths)
    (mapcar
     (lambda (socket)
       (cons (daemonctl--format-daemon-candidate socket widths)
             socket))
     sockets)))

(defvar daemonctl--socket-cache nil
  "Cache of `daemonctl--list-socket-paths' results.
Refreshed ONCE per live-refresh tick by
`daemonctl--refresh-socket-cache' and read from everywhere else.
Discovery is expensive (~100ms: a `list-system-processes' walk
over /proc plus one connect() probe per daemon) -- without the
cache it re-ran on EVERY redraw (sentinels fire 8+ times per
second), which was the live-refresh hang of the 2026-12-27
session.  Cache lives only while the prompt is open (cleared by
`daemonctl--stop-live-refresh'), so freshly created daemons are
picked up within one tick.")

(defun daemonctl--refresh-socket-cache ()
  "Re-run daemon discovery once and store it in `daemonctl--socket-cache'."
  (setq daemonctl--socket-cache (daemonctl--list-socket-paths)))

(defun daemonctl--cached-socket-paths ()
  "Cached socket paths (see `daemonctl--socket-cache')."
  (or daemonctl--socket-cache (daemonctl--list-socket-paths)))

(defcustom daemonctl-client-env nil
  "Extra environment for the emacsclient started by `daemonctl--attach'.
Alist of (NAME . VALUE); a nil VALUE removes NAME from the
client's environment.  Applied after the automatic Wayland fixup."
  :type '(alist :key-type string
                :value-type (choice string (const :tag "Unset" nil)))
  :group 'daemonctl)

(defun daemonctl--env-set (name value env)
  "Return ENV (a `process-environment' list) with NAME=VALUE prepended.
A nil VALUE removes NAME from ENV."
  (let ((env (seq-remove
              (lambda (var)
                (and (stringp var)
                     (string-match-p
                      (concat "\\`" (regexp-quote name) "=") var)))
              env)))
    (if value (cons (concat name "=" value) env) env)))

(defun daemonctl--wayland-display ()
  "Return this session's Wayland display name, or nil.
Taken from the environment, falling back to a wayland-[0-9]+
socket in XDG_RUNTIME_DIR."
  (or (let ((from-env (getenv "WAYLAND_DISPLAY")))
        (and from-env (not (string-empty-p from-env)) from-env))
      (let ((dir (getenv "XDG_RUNTIME_DIR")))
        (car (seq-filter
              (lambda (f) (string-match-p "\\`wayland-[0-9]+\\'" f))
              (and dir (file-directory-p dir) (directory-files dir)))))))

(defun daemonctl--client-environment ()
  "Return `process-environment' for the emacsclient of `daemonctl--attach'.

An emacsclient started from a GTK frame (a key binding, `M-x')
inherits GTK's own environment, which on a Wayland session has no
WAYLAND_DISPLAY: GDK is already running on X11 (XWayland) and
`gdk_get_display_arg_name' reports that X11 display.  The client
then sends \"-display <X display> -window-system\" and the pgtk
daemon creates the frame through GDK's X11 backend: Emacs pops up
its \"pure-GTK under X Window System\" warning window and
selection/keyboard handling degrades -- the frame itself works,
which makes this easy to miss.  With WAYLAND_DISPLAY set the
client reports the Wayland display and the frame is native."
  (let ((env process-environment)
        (wayland (daemonctl--wayland-display)))
    (when (and wayland (not (getenv "WAYLAND_DISPLAY")))
      (setq env (daemonctl--env-set "WAYLAND_DISPLAY" wayland env)))
    (dolist (cell daemonctl-client-env)
      (setq env (daemonctl--env-set (car cell) (cdr cell) env)))
    env))

(defun daemonctl--attach (socket)
  "Start an external emacsclient for the daemon listening on SOCKET.
Runs with `daemonctl--client-environment', so the frame it asks
the daemon for is created on the session's real (Wayland) display."
  (let ((process-environment (daemonctl--client-environment)))
    (call-process-shell-command
     (format "%s -n -c -s %s &"
             (shell-quote-argument daemonctl-emacsclient)
             (shell-quote-argument socket))
     nil 0)))


(defvar daemonctl--live-cands nil
  "Current candidate display strings for the live-updating table.
Refreshed periodically by `daemonctl--live-refresh' while the
`daemonctl' minibuffer is open; nil = use the static list.")

(defvar daemonctl--live-timer nil
  "Timer driving `daemonctl--live-refresh', or nil.")
(defvar daemonctl--refresh-busy nil
  "Re-entrancy guard for `daemonctl--live-refresh'.
The timer must never re-enter itself: a tick that somehow blocks
(a synchronous call buried in the redraw path) lets the next tick
stack on top of the previous one -- timers are re-entrant by
default in Emacs.  With the guard a re-entrant tick is skipped
instead of nested; `daemonctl--debug-depth' already logs it as a
d1 entry.")

(defcustom daemonctl-live-refresh 1
  "Seconds between live refreshes of the `daemonctl' candidate list, or nil.
When non-nil, a timer runs while the completion minibuffer is open,
re-querying each daemon's current line (the
`daemonctl--column-current-line' column) so the list shows what
daemons are doing in real time.  Queries are asynchronous
(`daemonctl--query-lines-async'); keep the interval >= 1 to stay
out of the way.  Candidates that changed display string keep
working: selection and the socket property travel with the string."
  :type '(choice (const :tag "Off -- snapshot at open" nil)
                 (integer :tag "Seconds between refreshes"))
  :group 'daemonctl)

(defun daemonctl--completion-table (cands)
  "Return a completion table for candidate strings CANDS
with completion category `daemonctl-category'.
While the minibuffer is open, `daemonctl--live-cands' (kept
current by `daemonctl--live-refresh') takes precedence over the
static CANDS."
  (lambda (str pred action)
    (if (eq action 'metadata)
        `(metadata (category . ,daemonctl-category))
      (complete-with-action action (or daemonctl--live-cands cands) str pred))))

(defun daemonctl--wait-for-daemon (name)
  "Wait for daemon NAME's socket to appear and report the result."
  (let ((socket (expand-file-name name (daemonctl--socket-dir)))
        (deadline (+ (float-time) 15.0)))
    (while (and (< (float-time) deadline)
                (not (daemonctl--socket-p socket)))
      (sit-for 0.25))
    (prog1 (daemonctl--socket-p socket)
      (if (daemonctl--socket-p socket)
          (daemonctl--message "daemonctl: daemon %s is up" name)
        (daemonctl--message "daemonctl: daemon %s did not come up in time (see *daemonctl*)"
                 name)))))

(defun daemonctl-new-daemon ()
  "Prompt for a name and start a new emacs daemon.
Can be called directly, or pressed as \[daemonctl-new-daemon] inside the
`daemonctl' completion minibuffer.  Display-related variables are
stripped from the child environment, so the daemon stays truly
headless -- a pgtk daemon that inherits DISPLAY/WAYLAND_DISPLAY
connects to GTK right away and dies when its first client frame
fails."
  (interactive)
  (daemonctl--message "daemonctl: new-daemon requested")
  (if (minibufferp)
      (progn
        (daemonctl--message "daemonctl: exiting daemonctl minibuffer first")
        ;; schedule BEFORE exiting: `exit-minibuffer' throws, so any
        ;; code after it in this command would never run.
        (run-at-time 0 nil #'daemonctl--new-daemon-at-top)
        ;; clear the input so finishing the minibuffer attaches nothing
        (delete-minibuffer-contents)
        (exit-minibuffer))
    (daemonctl--new-daemon-at-top)))

(defun daemonctl--new-daemon-at-top ()
  "Prompt for a name and start a new emacs daemon.
Display-related variables are stripped from the child
environment, so the daemon stays truly headless -- a pgtk daemon
that inherits DISPLAY/WAYLAND_DISPLAY connects to GTK right away
and dies when its first client frame fails."
  (let* ((name (string-trim (read-from-minibuffer "New emacs daemon name: ")))
         (existing (mapcar #'file-name-nondirectory (daemonctl--list-sockets))))
    (daemonctl--message "daemonctl: new-daemon name=%S existing=%S" name existing)
    (when (string-empty-p name)
      (user-error "Daemon name must not be empty"))
    ;; guard against junk sneaking in (e.g. a prefilled nested minibuffer):
    ;; a daemon name is a socket name, so it must be a simple token
    (unless (string-match-p "\\`[A-Za-z0-9_.-]+\\'" name)
      (user-error "Daemon name must contain only letters, digits, '.', '_' or '-'. Got: %S" name))
    (when (member name (mapcar #'file-name-nondirectory (daemonctl--list-sockets)))
      (user-error "Daemon %s already exists" name))
    (let ((process-environment
           (seq-filter
            (lambda (var)
              (not (and (stringp var)
                        (string-match-p
                         "\\`\\(DISPLAY\\|WAYLAND_DISPLAY\\|GDK_BACKEND\\|XDG_SESSION_TYPE\\|QT_QPA_PLATFORM\\)\\(=\\|\\'\\)"
                         var))))
            process-environment)))
      (start-process "daemonctl-new" "*daemonctl*"
                     daemonctl-emacs (concat "--daemon=" name)))
    (when (daemonctl--wait-for-daemon name)
      ;; daemon is up -- attach right away, no second completion round needed
      (daemonctl--attach (expand-file-name name (daemonctl--socket-dir))))))

(defun daemonctl--live-refresh ()
  "Re-query the daemons and redraw the open completion UI.
Runs on `daemonctl--live-timer' while the `daemonctl' minibuffer
is open; a no-op (and self-disabling) once the minibuffer is gone.
All daemon round-trips happen in `daemonctl--query-lines-async'
processes -- spawning is non-blocking and C-g always works.
NOTE: process sentinels must NOT call this function: sentinel ->
here -> query-lines-async -> spawn -> fast answer -> sentinel ...
nests synchronously and blows \"Lisp nesting exceeds
max-lisp-eval-depth\".  Sentinels call the I/O-free
`daemonctl--redraw' instead; this timer is what re-queries."
  ;; GOTCHA: `minibufferp' (the old test) looks at the CURRENT
  ;; buffer, which in a TIMER callback is never the minibuffer --
  ;; the timer kept self-cancelling on its first tick and live
  ;; refresh silently died 1s after the prompt opened.
  ;; GOTCHA #2: timers are RE-ENTRANT.  If one tick blocks somewhere
  ;; inside the redraw path, the next tick stacks ON TOP of it --
  ;; each nesting level re-queries and re-draws, a pile-up that ends
  ;; as a dead, C-g-proof session.  The `daemonctl--refresh-busy'
  ;; guard makes a re-entrant tick a no-op instead of a nest.
  (if daemonctl--refresh-busy
      (daemonctl--dlog "tick: SKIPPED, previous tick still on the stack")
    (setq daemonctl--refresh-busy t)
    (unwind-protect
        (if (not (active-minibuffer-window))
            (progn
              (daemonctl--dlog "live-refresh: minibuffer gone, stopping")
              (daemonctl--stop-live-refresh))
          (daemonctl--dlog "tick: query+redraw")
          ;; socket discovery is EXPENSIVE (~100ms: list-system-
          ;; processes over /proc + a connect probe per daemon) -- it
          ;; runs ONCE per tick here, never inside the per-sentinel
          ;; redraws (which fire 8+ times per second once queries
          ;; start answering).
          (daemonctl--refresh-socket-cache)
          (daemonctl--query-lines-async)
          ;; redraw with whatever the cache currently holds
          (daemonctl--redraw))
      (setq daemonctl--refresh-busy nil))))

(defun daemonctl--start-live-refresh ()
  "Start `daemonctl--live-timer' if `daemonctl-live-refresh' is set."
  (when (and daemonctl-live-refresh (null daemonctl--live-timer))
    (setq daemonctl--live-timer
          (run-with-timer daemonctl-live-refresh
                          daemonctl-live-refresh
                          #'daemonctl--live-refresh))))

(defun daemonctl--stop-live-refresh ()
  "Cancel `daemonctl--live-timer' and clear the live candidate list."
  (when daemonctl--live-timer
    (cancel-timer daemonctl--live-timer)
    (setq daemonctl--live-timer nil))
  (setq daemonctl--live-cands nil
        daemonctl--socket-cache nil))

;;;###autoload
(defun daemonctl ()
  "Select an emacs daemon and open a new client frame for it.

RET (or any selection) opens a new emacsclient frame for the
chosen daemon.  While the completion list is shown, \[daemonctl-new-daemon]
starts a new daemon and \[daemonctl--kill-daemon] kills the one under point
without leaving the minibuffer.  When no daemon is running, offer
to start one."
  (interactive)
  (setq daemonctl--debug-depth 0)
  (daemonctl--dlog "daemonctl: open, depth reset")
  (let ((daemons (daemonctl--daemons)))
    (when (null daemons)
      (if (y-or-n-p "No running emacs daemons.  Start a new one? ")
	          (daemonctl-new-daemon)
	        (user-error "No running emacs daemons found")))
    (setq daemonctl--alist daemons)
    (daemonctl--message "daemonctl: candidates=%S" (mapcar #'car daemons))
    (when-let ((choice
                (minibuffer-with-setup-hook
                    (lambda ()
                      (daemonctl--message "daemonctl: binding M-c (create) or M-n (new) / M-k (kill) in minibuffer")
                      ;; `minibuffer-local-map' is the common ancestor:
                      ;; vertico-map (and mct, icomplete, ...) inherit
                      ;; from it, as does the default completion map.
                      ;; Binding here works in every completion UI.
                      (define-key minibuffer-local-map (kbd "M-c") #'daemonctl-new-daemon)
                      (define-key minibuffer-local-map (kbd "M-n") #'daemonctl-new-daemon)
                      (define-key minibuffer-local-map (kbd "M-k") #'daemonctl--kill-from-minibuffer)
                      ;; in the *Completions* buffer: C-k kills the candidate
                      ;; under point (see its docstring).  Harmless in other
                      ;; completions' buffers: not daemon candidates -> message.
                      (define-key completion-list-mode-map (kbd "M-k") #'daemonctl--kill-from-completions)
                      ;; live refresh: timer alive only while this minibuffer exists
                      (add-hook 'minibuffer-exit-hook #'daemonctl--stop-live-refresh)
                      ;; option A (2026-12-27): fire the first query
                      ;; round IMMEDIATELY, not on the timer's first
                      ;; tick 1s later.  The candidates shown at open
                      ;; come from the line cache; on a fresh emacs it
                      ;; is empty, so the columns (buffer/lineno/text)
                      ;; appeared only after ~1s.  Spawning the queries
                      ;; here is the same non-blocking machinery as the
                      ;; tick -- spawning never blocks, sentinels
                      ;; publish + redraw on their own -- it just starts
                      ;; one round-trip earlier, so columns land on the
                      ;; FIRST paint (emacsclient round-trip is tens of
                      ;; ms).  The socket cache is warm already (built
                      ;; for the candidate list above), so this is cheap.
                      (daemonctl--refresh-socket-cache)
                      (daemonctl--query-lines-async)
                      (daemonctl--start-live-refresh))
                  (completing-read
                   daemonctl-prompt
                   (daemonctl--completion-table (mapcar #'car daemons))
                   nil t nil
                   'daemonctl-history))))
      (daemonctl--message "daemonctl: choice=%S" choice)
      ;; Resolve the socket.  GOTCHA: display strings CHANGE while the
      ;; prompt is open (the live column fills in once the line cache
      ;; warms up), and the completion machinery strips text
      ;; properties from what it returns -- so `assoc' against the
      ;; alist built at open time fails on FIRST open of a fresh
      ;; emacs (cache empty then: candidates had no columns; the
      ;; returned choice has them).  The daemon NAME (first token of
      ;; the display string) is the only stable identity -- resolve
      ;; through it.
      (when-let ((socket (daemonctl--resolve-socket choice)))
        (if (equal socket (daemonctl--current-socket))
            (daemonctl--message "daemonctl: %s is the daemon this Emacs is already connected to; not attaching" (file-name-nondirectory socket))
          (daemonctl--attach socket))))))

(defun daemonctl--resolve-socket (choice)
  "Resolve the CHOICE string from `completing-read' to a socket path.
Order: exact alist match (fast path), the `daemonctl--socket'
text property (when the UI preserves it), then the daemon name --
the first whitespace-delimited token of the display string,
matched against the socket basenames in `daemonctl--alist'.
A daemon name IS the socket name (there is no rename), so the
name is unambiguous -- but only exact matches are taken, never a
prefix guess."
  (or
   ;; exact display string as built at prompt open
   (cdr (assoc choice daemonctl--alist))
   ;; the UI kept the property (some paths do)
   (get-text-property 0 'daemonctl--socket choice)
   ;; name token -> socket basename.  GOTCHA: the candidate line's
   ;; segments are separated by what LOOKS like spaces but is partly
   ;; NO-BREAK SPACE (U+00A0, from `truncate-string-to-width' padding
   ;; after propertized segments) -- \\s- does NOT match U+00A0 in
   ;; Emacs syntax tables, so \\`\\s-*\\([^\\s-]+\\) captured the WHOLE
   ;; line.  Use an explicit char class instead.
   (let* ((name (and (stringp choice)
                     (string-match "[^[:space:][:cntrl:]]+" choice)
                     (match-string 0 choice)))
          (entry (and name
                      (seq-find (lambda (e)
                                  (equal (file-name-nondirectory (cdr e))
                                         name))
                                daemonctl--alist))))
     (when entry
       (daemonctl--message "daemonctl: resolved choice by name %S -> %s" name (cdr entry)))
     (cdr entry))))

(defun daemonctl--kill-from-minibuffer ()
  "Kill the daemon selected by the minibuffer input.
If the input is not an unambiguous daemon name, exit the
completion minibuffer and ask explicitly which daemon to kill."
  (interactive)
  (let ((target (daemonctl--selected-candidate)))
    (daemonctl--message "daemonctl: k pressed, selected candidate=%S" target)
    ;; schedule BEFORE exiting: `exit-minibuffer' throws, so any
    ;; code after it in this command would never run.
    (if target
        (run-at-time 0 nil #'daemonctl--kill-daemon target)
      ;; empty or ambiguous input: no target, nothing to kill
      (daemonctl--message "daemonctl: no unambiguous daemon selected -- not killing anything"))
    ;; clear the input so finishing the minibuffer attaches nothing
    (delete-minibuffer-contents)
    (exit-minibuffer)))

(defun daemonctl--selected-candidate ()
  "Return the daemon selected by the minibuffer input, or nil.

The completion machinery exposes one selection: the minibuffer
input; if the input names a daemon, that one is used; if it's a
unique prefix, that daemon.  If the input is empty or matches
nothing, fall back to the candidate highlighted in the
*Completions* buffer (moved there by the arrow keys under
`minibuffer-visible-completions').  If nothing is unambiguous,
nil -- the caller must ask, never guess."
  (let* ((input (minibuffer-contents-no-properties))
         (exact (assoc input daemonctl--alist)))
    (cond
     (exact
      (daemonctl--message "daemonctl: selection by input: %s" input)
      input)
     ((string-empty-p input)
      (daemonctl--message "daemonctl: empty input -- checking highlighted candidate")
      (daemonctl--candidate-at-point))
     (t
      (pcase-let* ((matches (mapcar #'car
                                    (seq-filter (lambda (e)
                                                  (string-prefix-p input (car e)))
                                                daemonctl--alist)))
                   (`(,single) matches))
        (cond
         (single
          (daemonctl--message "daemonctl: unique prefix %S -> %s" input single)
          single)
         (matches
          (daemonctl--message "daemonctl: ambiguous prefix %S matches %S -- no selection"
                   input (car matches))
          nil)
         (t
          (daemonctl--message "daemonctl: input %S matches nothing -- checking highlighted candidate" input)
          (daemonctl--candidate-at-point))))))))

(defun daemonctl--candidate-at-point ()
  "Return the highlighted completion candidate, or nil.

Stock Emacs 30 (`minibuffer-visible-completions'): the highlight
is point in the *Completions* buffer.  Vertico, if present: its
internal function `vertico--candidate' (probed via `fboundp', no
require -- absent vertico simply skips this branch).  Neither:
nil -- never guess."
  (cond
   ;; vertico: `vertico--candidate' is a FUNCTION returning the
   ;; highlighted candidate (probed via `fboundp', no require --
   ;; absent vertico simply skips this branch).
   ((and (fboundp 'vertico--candidate)
         (minibufferp))
    (let ((cand (ignore-errors (vertico--candidate))))
      (if (assoc cand daemonctl--alist)
          (progn
            (daemonctl--message "daemonctl: vertico highlighted candidate: %s" cand)
            cand)
        (daemonctl--message "daemonctl: vertico candidate %S is not a daemon" cand)
        nil)))
   ;; stock UI: highlight == point in the *Completions* buffer.
   (t
    (let* ((window (get-buffer-window "*Completions*" t))
           (cand
            (when window
              (with-current-buffer "*Completions*"
                (buffer-substring-no-properties
                 (line-beginning-position)
                 (line-end-position))))))
      (cond
       ((not window)
        (daemonctl--message "daemonctl: no *Completions* buffer displayed")
        nil)
       ((and cand (not (string-empty-p cand))
             (assoc cand daemonctl--alist))
        (daemonctl--message "daemonctl: highlighted candidate: %s" cand)
        cand)
       (t
        (daemonctl--message "daemonctl: point is not on a daemon candidate")
        nil))))))

(defun daemonctl--kill-from-completions ()
  "Kill the daemon candidate under point in the *Completions* buffer.
Bound in `completion-list-mode-map': candidates are propertized
with `daemonctl--socket', so the target is read straight from
the text property under point.  If point is not on a daemonctl
candidate, nothing is killed."
  (interactive)
  (let* ((cand (or (get-text-property (point) 'daemonctl--socket)
                   ;; base completion also propertizes candidates:
                   (get-text-property (point) 'completion--string)))
         (name (and cand (file-name-nondirectory cand))))
    (daemonctl--message "daemonctl: k in completions buffer, candidate=%S" name)
    (if (and name (assoc name daemonctl--alist))
        (daemonctl--kill-daemon name)
      (daemonctl--message "daemonctl: point is not on a daemonctl candidate -- not killing anything"))))

(defconst daemonctl-kill-expression
  (concat "(progn"
          " (setq confirm-kill-processes nil)"
          " (dolist (buf (buffer-list))"
          "   (with-current-buffer buf"
          "     (when (and buffer-file-name (buffer-modified-p))"
          "       (ignore-errors"
          "         (write-region (point-min) (point-max) buffer-file-name nil 'silent)))))"
          " (kill-emacs))")
  "Prompt-free expression sent to a daemon to make it save and quit.

`save-some-buffers' with a non-nil ARG is NOT prompt-free inside a
frameless daemon: it still asks `file changed since visited, save
anyway?', `buffer does not end in newline, add one?', `directory
does not exist, create?' and similar questions.  A daemon has no
frame to ask in, so any such question blocks the whole main loop
forever -- `emacsclient' cannot connect and the process must be
killed externally.  Hence buffers are written with `write-region',
which never asks, and `kill-emacs' (the low-level primitive, no
query hooks) is used instead of `save-buffers-kill-emacs'.")

(defun daemonctl--kill-daemon (target)
  "Kill the emacs daemon of candidate TARGET.

TARGET is the display string of a `daemonctl' candidate; the
corresponding daemon is told to kill itself.  Asks for
confirmation first."
  (interactive "sDaemon to kill: ")
  (daemonctl--message "daemonctl: kill-daemon target=%S alist=%S" target daemonctl--alist)
  (let ((socket (or (get-text-property 0 'daemonctl--socket target)
                    (cdr (assoc target daemonctl--alist))
                    (user-error "No such emacs daemon: %s" target))))
    ;; resize-mini-windows t: the default `grow-only' never shrinks a
    ;; non-empty minibuffer window.  This prompt runs from a timer
    ;; RIGHT after `exit-minibuffer' closed the (possibly tall,
    ;; candidate-list-sized) vertico minibuffer -- with grow-only the
    ;; new 1-line question inherits that grown height and the window
    ;; stays 6-7 lines tall with one line of content.  `t' resizes it
    ;; exactly to fit the question.
    (when (let ((resize-mini-windows t))
            (yes-or-no-p
             (format "Kill emacs daemon %s? " (file-name-nondirectory socket))))
      (daemonctl--message "daemonctl: confirmed, sending quit to socket=%s" socket)
      (start-process "daemonctl-kill" "*daemonctl*"
                     daemonctl-emacsclient
                     ;; -a false: don't fall back to spawning an editor
                     ;; if the socket is stale/dead.
                     "-a" "false"
                     "-s" socket "-e" daemonctl-kill-expression)
      ;; NOTE: `resize-mini-windows' is back to the default here, and
      ;; this final message is echoed while the minibuffer window
      ;; still carries the vertico candidate-list height -- the user
      ;; SEES the window balloon.  Echo the message while the
      ;; minibuffer is FORCED to a single line instead: sit-for keeps
      ;; it visible for 1 second, then the window collapses.
      (let ((resize-mini-windows t))
        (with-temp-message (format "daemonctl: asked daemon %s to quit"
                                   (file-name-nondirectory socket))
          (sit-for 1))))))

(provide 'daemonctl)
;;; daemonctl.el ends here
