;;; daemon-ctl.el --- Connect to emacs daemons from Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Aleksey Ganzha

;; Author: Aleksey Ganzha <aganzha@yandex.ru>
;; URL https://github.com/aganzha/daemon-ctl
;; Version: 0.1.0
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
;; Provides `daemon-ctl', which lists running emacs daemons (their
;; server sockets, discovered via `ps aux') in the
(defun daemon-ctl--list-sockets ()
  "Return a list of socket paths of all running emacs daemons.
May be empty when no daemon is running."
  (let ((dir (daemon-ctl--socket-dir)))
    (when (file-directory-p dir)
      (seq-filter
       #'file-socket-p
       (directory-files dir t)))))
;; and `daemon-ctl-kill-daemon', an embark action which tells the
;; selected daemon to kill itself.  There is no rename action: a
;; daemon name IS its socket name and cannot be renamed.
;;

;;; Code:

(defvar embark-keymap-alist)

(defgroup daemon-ctl nil
  "Control emacs daemons from Emacs."
  :group 'convenience)

(defcustom daemon-ctl-emacsclient "emacsclient"
  "Path to the emacsclient executable used to talk to daemons."
  :type 'string
  :group 'daemon-ctl)

(defcustom daemon-ctl-emacs "emacs"
  "Path to the emacs executable used to start new daemons."
  :type 'string
  :group 'daemon-ctl)

(defcustom daemon-ctl-prompt "emacs daemon: "
  "Minibuffer prompt."
  :type 'string
  :group 'daemon-ctl)

(defcustom daemon-ctl-category 'daemon-ctl
  "Completion category for `daemon-ctl' candidates.
Used to dispatch annotators and actions."
  :type 'symbol
  :group 'daemon-ctl)

(defcustom daemon-ctl-socket-dir nil
  "Directory holding emacs server sockets.
When nil, it is taken from `server-socket-dir' of the current
instance, falling back to \"${TMPDIR:-/tmp}/emacs$UID\"."
  :type '(choice (const :tag "Derive automatically" nil)
                 (directory :tag "Directory"))
  :group 'daemon-ctl)

(defcustom daemon-ctl-frame-undecorated t
  "When non-nil, client frames of this daemon are undecorated.
Added to `default-frame-alist' as (undecorated . VALUE)."
  :type 'boolean
  :group 'daemon-ctl)

(defcustom daemon-ctl-frame-fullscreen 'maximized
  "Fullscreen mode for client frames of this daemon.
Added to `default-frame-alist' as (fullscreen . FULLSCREEN).
Nil means do not set it."
  :type '(choice (const :tag "Don't set" nil)
                 (const :tag "Maximized" maximized)
                 (const :tag "Fullboth" fullboth)
                 (const :tag "Fullscreen" fullscreen))
  :group 'daemon-ctl)

(defcustom daemon-ctl-frame-alpha-background 1.0
  "Alpha background for client frames of this daemon.
Added to `default-frame-alist' as (alpha-background . VALUE)."
  :type 'number
  :group 'daemon-ctl)

(defcustom daemon-ctl-frame-vertical-scroll-bars nil
  "Vertical scrollbars for client frames of this daemon.
Added to `default-frame-alist' as (vertical-scroll-bars . VALUE)."
  :type '(choice (const :tag "No scrollbars" nil)
                 (const :tag "Show scrollbars" t)
                 (const :tag "Left" left)
                 (const :tag "Right" right))
  :group 'daemon-ctl)

(defun daemon-ctl--apply-frame-params ()
  "Apply `daemon-ctl-frame-*' defaults to `default-frame-alist'.
Only effective in a daemon: frames are created there, on the
side, when `emacsclient -c' connects."
  (when (daemonp)
    (add-to-list 'default-frame-alist
                 (cons 'undecorated daemon-ctl-frame-undecorated))
    (when daemon-ctl-frame-fullscreen
      (add-to-list 'default-frame-alist
                   (cons 'fullscreen daemon-ctl-frame-fullscreen)))
    (add-to-list 'default-frame-alist
                 (cons 'vertical-scroll-bars
                       daemon-ctl-frame-vertical-scroll-bars))
    (when daemon-ctl-frame-alpha-background
      (add-to-list 'default-frame-alist
                   (cons 'alpha-background daemon-ctl-frame-alpha-background)))))

(daemon-ctl--apply-frame-params)

(defun daemon-ctl--socket-indicator ()
  "Mode-line element showing this instance's server socket, or \"\"."
  (if (daemonp)
      (propertize
       (format "[%s] " (or (bound-and-true-p server-name) "unknown"))
       'face '(:foreground "red")
       'help-echo "emacsclient server socket")
    ""))

(defcustom daemon-ctl-mode-line-indicator t
  "Whether to show the server socket name in the mode line."
  :type 'boolean
  :group 'daemon-ctl)

(defun daemon-ctl--update-mode-line ()
  "Put the socket indicator at the end of the global mode line."
  (setq-default mode-line-misc-info
                (delete '(:eval (daemon-ctl--socket-indicator))
                        (default-value 'mode-line-misc-info)))
  (when daemon-ctl-mode-line-indicator
    (add-to-list 'mode-line-misc-info
                 '(:eval (daemon-ctl--socket-indicator))
                 'append))
  (dolist (f (frame-list))
    (force-mode-line-update t)))

(defun daemon-ctl--enable-mode-line ()
  "Install the mode-line hook once the server may be running."
  (remove-hook 'after-init-hook #'daemon-ctl--enable-mode-line)
  (if (daemonp)
      (add-hook 'server-after-make-frame-hook
                #'daemon-ctl--update-mode-line)
    (daemon-ctl--update-mode-line)))

(add-hook 'after-init-hook #'daemon-ctl--enable-mode-line)

(defvar daemon-ctl--alist nil
  "Alist of (display-string . socket-path).")

(defun daemon-ctl--socket-p (file)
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

(defun daemon-ctl--socket-type (file)
  "Describe what FILE looks like, for debugging."
  (let ((attrs (file-attributes file)))
    (cond
     ((null attrs) "missing")
     ((and (fboundp 'file-socket-p) (file-socket-p file)) "socket")
     ((stringp (nth 8 attrs))
      (format "mode=%S first-char=%c" (nth 8 attrs) (aref (nth 8 attrs) 0)))
     (t "symlink?"))))

(defun daemon-ctl--socket-dir ()
  "Return the directory holding emacs server sockets."
  (or daemon-ctl-socket-dir
      (expand-file-name
       "emacs"
       (or (getenv "XDG_RUNTIME_DIR")
           (expand-file-name
            (format "emacs%d" (user-uid))
            (or (getenv "TMPDIR") "/tmp"))))))

(defun daemon-ctl--current-socket ()
  "Socket path of the daemon this Emacs instance serves, or nil."
  (when (and (bound-and-true-p server-process)
             (process-live-p server-process)
             (boundp 'server-name))
    (expand-file-name server-name (daemon-ctl--socket-dir))))

(defun daemon-ctl--list-socket-paths ()
  "Return a list of socket paths of all running emacs daemons.
May be empty when no daemon is running.
Daemons are discovered via `ps aux' (any `emacs' process running
with a --daemon argument, incl. the plain `--daemon' form whose
socket name is `server'), then mapped onto sockets in the
directory returned by `daemon-ctl--socket-dir'."
  (let* ((dir (daemon-ctl--socket-dir))
         (names nil)
         (ps-lines nil)
         (matched nil))
    (message "daemon-ctl: socket dir = %S" dir)
    (with-temp-buffer
      (insert (shell-command-to-string "ps aux"))
      (goto-char (point-min))
      (while (re-search-forward
              "^\\(?:\\S-+\\s-+\\)\\{10\\}\\(.+\\)$" nil t)
        (let ((args (match-string 1)))
          (when (and (string-match-p "\\<emacs\\>" args)
                     (not (string-match-p "\\<emacsclient\\>" args)))
            (push args ps-lines)
            (when (string-match "--daemon=\\s-*\\([[:alnum:]_.-]+\\)\\|--daemon\\s-\\+\\([[:alnum:]_.-]+\\)\\|--daemon\\s-*$"
                                args)
              (push (or (match-string 1 args)
                        (match-string 2 args)
                        "server")
                    matched)
              (message "daemon-ctl: ps line matched daemon: %S" args)))))
      (message "daemon-ctl: emacs-looking ps lines:\n%s"
               (mapconcat (lambda (l) (format "  %S" l)) (nreverse ps-lines) "\n"))
      (message "daemon-ctl: daemon names from ps: %S" (reverse matched)))
    (setq names (nreverse matched))
    (let ((paths (mapcar (lambda (name)
                           (expand-file-name name dir))
                         names)))
      (message "daemon-ctl: candidate socket paths: %S" paths)
      (message "daemon-ctl: dir contents: %S"
               (and (file-directory-p dir)
                    (directory-files dir)))
      (message "daemon-ctl: socket probes: %S"
               (mapcar (lambda (p)
                         (cons (file-name-nondirectory p)
                               (daemon-ctl--socket-type p)))
                       paths))
      (let ((result (seq-filter #'daemon-ctl--socket-p paths)))
        (message "daemon-ctl: found %d socket(s): %S" (length result) result)
        result))))

(defun daemon-ctl--list-sockets ()
  "Return a list of daemon socket names (no directory part)."
  (mapcar #'file-name-nondirectory (daemon-ctl--list-socket-paths)))

(defun daemon-ctl--daemons ()
  "Return an alist of (display-string . socket-path) for running daemons.
All daemons are listed, including the one the current instance is
a client of."
  (mapcar
   (lambda (socket)
     (cons (propertize (file-name-nondirectory socket)
                       'daemon-ctl--socket socket)
           socket))
   (daemon-ctl--list-socket-paths)))

(defun daemon-ctl--attach (socket)
  "Start an external emacsclient for the daemon listening on SOCKET."
  (call-process-shell-command
   (format "emacsclient -n -c -s %s &" (shell-quote-argument socket))
   nil 0))


(defun daemon-ctl--completion-table (cands)
  "Return a completion table for candidate strings CANDS
with completion category `daemon-ctl-category'."
  (lambda (str pred action)
    (if (eq action 'metadata)
        `(metadata (category . ,daemon-ctl-category))
      (complete-with-action action cands str pred))))

(defun daemon-ctl--wait-for-daemon (name)
  "Wait for daemon NAME's socket to appear and report the result."
  (let ((socket (expand-file-name name (daemon-ctl--socket-dir)))
        (deadline (+ (float-time) 15.0)))
    (while (and (< (float-time) deadline)
                (not (daemon-ctl--socket-p socket)))
      (sit-for 0.25))
    (if (daemon-ctl--socket-p socket)
        (message "daemon-ctl: daemon %s is up" name)
      (message "daemon-ctl: daemon %s did not come up in time (see *daemon-ctl*)"
               name))))

(defun daemon-ctl-new-daemon ()
  "Prompt for a name and start a new emacs daemon.
Can be called directly, or pressed as \[daemon-ctl-new-daemon] inside the
`daemon-ctl' completion minibuffer.  Display-related variables are
stripped from the child environment, so the daemon stays truly
headless -- a pgtk daemon that inherits DISPLAY/WAYLAND_DISPLAY
connects to GTK right away and dies when its first client frame
fails."
  (interactive)
  (message "daemon-ctl: new-daemon requested")
  (if (minibufferp)
      (progn
        (message "daemon-ctl: exiting daemon-ctl minibuffer first")
        ;; schedule BEFORE exiting: `exit-minibuffer' throws, so any
        ;; code after it in this command would never run.
        (run-at-time 0 nil #'daemon-ctl--new-daemon-at-top)
        ;; clear the input so finishing the minibuffer attaches nothing
        (delete-minibuffer-contents)
        (exit-minibuffer))
    (daemon-ctl--new-daemon-at-top)))

(defun daemon-ctl--new-daemon-at-top ()
  "Prompt for a name and start a new emacs daemon.
Display-related variables are stripped from the child
environment, so the daemon stays truly headless -- a pgtk daemon
that inherits DISPLAY/WAYLAND_DISPLAY connects to GTK right away
and dies when its first client frame fails."
  (let* ((name (string-trim (read-from-minibuffer "New emacs daemon name: ")))
         (existing (mapcar #'file-name-nondirectory (daemon-ctl--list-sockets))))
    (message "daemon-ctl: new-daemon name=%S existing=%S" name existing)
    (when (string-empty-p name)
      (user-error "Daemon name must not be empty"))
    ;; guard against junk sneaking in (e.g. a prefilled nested minibuffer):
    ;; a daemon name is a socket name, so it must be a simple token
    (unless (string-match-p "\\`[A-Za-z0-9_.-]+\\'" name)
      (user-error "Daemon name must contain only letters, digits, '.', '_' or '-'. Got: %S" name))
    (when (member name (mapcar #'file-name-nondirectory (daemon-ctl--list-sockets)))
      (user-error "Daemon %s already exists" name))
    (let ((process-environment
           (seq-filter
            (lambda (var)
              (not (and (stringp var)
                        (string-match-p
                         "\\`\\(DISPLAY\\|WAYLAND_DISPLAY\\|GDK_BACKEND\\|XDG_SESSION_TYPE\\|QT_QPA_PLATFORM\\)\\(=\\|\\'\\)"
                         var))))
            process-environment)))
      (start-process "daemon-ctl-new" "*daemon-ctl*"
                     daemon-ctl-emacs (concat "--daemon=" name)))
    (daemon-ctl--wait-for-daemon name)))

;;;###autoload
(defun daemon-ctl ()
  "Select an emacs daemon and open a new client frame for it.

RET (or any selection) opens a new emacsclient frame for the
chosen daemon.  While the completion list is shown, \[daemon-ctl-new-daemon]
starts a new daemon and \[daemon-ctl--kill-daemon] kills the one under point
without leaving the minibuffer.  When no daemon is running, offer
to start one."
  (interactive)
  (let ((daemons (daemon-ctl--daemons)))
    (when (null daemons)
      (if (y-or-n-p "No running emacs daemons.  Start a new one? ")
	          (daemon-ctl-new-daemon)
	        (user-error "No running emacs daemons found")))
    (setq daemon-ctl--alist daemons)
    (message "daemon-ctl: candidates=%S" (mapcar #'car daemons))
    (when-let ((choice
                (minibuffer-with-setup-hook
                    (lambda ()
                      (message "daemon-ctl: binding C-c (create) / C-k (kill) in minibuffer")
                      ;; `minibuffer-local-map' is the common ancestor:
                      ;; vertico-map (and mct, icomplete, ...) inherit
                      ;; from it, as does the default completion map.
                      ;; Binding here works in every completion UI.
                      (define-key minibuffer-local-map (kbd "M-c") #'daemon-ctl-new-daemon)
                      (define-key minibuffer-local-map (kbd "M-n") #'daemon-ctl-new-daemon)
                      (define-key minibuffer-local-map (kbd "M-k") #'daemon-ctl--kill-from-minibuffer)
                      ;; in the *Completions* buffer: C-k kills the candidate
                      ;; under point (see its docstring).  Harmless in other
                      ;; completions' buffers: not daemon candidates -> message.
                      (define-key completion-list-mode-map (kbd "M-k") #'daemon-ctl--kill-from-completions))
                  (completing-read
                   daemon-ctl-prompt
                   (daemon-ctl--completion-table (mapcar #'car daemons))
                   nil t nil
                   'daemon-ctl-history))))
      (message "daemon-ctl: choice=%S" choice)
      (when-let ((entry (assoc choice daemons)))
        (daemon-ctl--attach (cdr entry))))))

(defun daemon-ctl--kill-from-minibuffer ()
  "Kill the daemon selected by the minibuffer input.
If the input is not an unambiguous daemon name, exit the
completion minibuffer and ask explicitly which daemon to kill."
  (interactive)
  (let ((target (daemon-ctl--selected-candidate)))
    (message "daemon-ctl: k pressed, selected candidate=%S" target)
    ;; schedule BEFORE exiting: `exit-minibuffer' throws, so any
    ;; code after it in this command would never run.
    (if target
        (run-at-time 0 nil #'daemon-ctl--kill-daemon target)
      ;; empty or ambiguous input: no target, nothing to kill
      (message "daemon-ctl: no unambiguous daemon selected -- not killing anything"))
    ;; clear the input so finishing the minibuffer attaches nothing
    (delete-minibuffer-contents)
    (exit-minibuffer)))

(defun daemon-ctl--selected-candidate ()
  "Return the daemon selected by the minibuffer input, or nil.

The base completion machinery exposes exactly one selection: the
minibuffer input.  If the input names a daemon, that one is used;
if it's a unique prefix, that daemon; if it is empty or
ambiguous, nil -- the caller must ask, never guess."
  (let* ((input (minibuffer-contents-no-properties))
         (exact (assoc input daemon-ctl--alist)))
    (cond
     (exact
      (message "daemon-ctl: selection by input: %s" input)
      input)
     ((string-empty-p input)
      (message "daemon-ctl: empty input -- no selection")
      nil)
     (t
      (pcase-let* ((matches (mapcar #'car
                                    (seq-filter (lambda (e)
                                                  (string-prefix-p input (car e)))
                                                daemon-ctl--alist)))
                   (`(,single) matches))
        (cond
         (single
          (message "daemon-ctl: unique prefix %S -> %s" input single)
          single)
         (matches
          (message "daemon-ctl: ambiguous prefix %S matches %S -- no selection"
                   input (car matches))
          nil)
         (t
          (message "daemon-ctl: input %S matches nothing" input)
          nil)))))))



(defun daemon-ctl--kill-from-completions ()
  "Kill the daemon candidate under point in the *Completions* buffer.
Bound in `completion-list-mode-map': candidates are propertized
with `daemon-ctl--socket', so the target is read straight from
the text property under point.  If point is not on a daemon-ctl
candidate, nothing is killed."
  (interactive)
  (let* ((cand (or (get-text-property (point) 'daemon-ctl--socket)
                   ;; base completion also propertizes candidates:
                   (get-text-property (point) 'completion--string)))
         (name (and cand (file-name-nondirectory cand))))
    (message "daemon-ctl: k in completions buffer, candidate=%S" name)
    (if (and name (assoc name daemon-ctl--alist))
        (daemon-ctl--kill-daemon name)
      (message "daemon-ctl: point is not on a daemon-ctl candidate -- not killing anything"))))

(defun daemon-ctl--kill-daemon (target)
  "Kill the emacs daemon of candidate TARGET.

TARGET is the display string of a `daemon-ctl' candidate; the
corresponding daemon is told to kill itself.  Asks for
confirmation first."
  (interactive "sDaemon to kill: ")
  (message "daemon-ctl: kill-daemon target=%S alist=%S" target daemon-ctl--alist)
  (let ((socket (or (cdr (assoc target daemon-ctl--alist))
                    (user-error "No such emacs daemon: %s" target))))
    (when (yes-or-no-p (format "Kill emacs daemon %s? " (file-name-nondirectory socket)))
      (message "daemon-ctl: confirmed, sending quit to socket=%s" socket)
      (start-process "daemon-ctl-kill" "*daemon-ctl*"
                     daemon-ctl-emacsclient
                     "-s" socket "-e" "(save-buffers-kill-emacs)")
      (message "daemon-ctl: asked daemon %s to quit"
               (file-name-nondirectory socket)))))

(provide 'daemon-ctl)
;;; daemon-ctl.el ends here
