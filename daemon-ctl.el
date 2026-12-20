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
Used by marginalia and embark to dispatch annotators/actions."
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

(defun daemon-ctl-new-daemon (&optional _target)
  "Prompt for a name and start a new emacs daemon (embark action).
Display-related variables are stripped from the child
environment, so the daemon stays truly headless -- a pgtk daemon
that inherits DISPLAY/WAYLAND_DISPLAY connects to GTK right away
and dies when its first client frame fails."
  (interactive)
  ;; NOTE: when fired as an embark action, embark runs the command right
  ;; after its own minibuffer setup with a pre-filled minibuffer and a
  ;; post-command-hook; a prompt opened in that state gets killed
  ;; instantly by that hook and returns the leftover text (the embark
  ;; target).  So instead of prompting, always schedule at top level.
  (run-at-time 0 nil #'daemon-ctl--new-daemon-at-top))

(defun daemon-ctl--new-daemon-at-top ()
  "Prompt for a name and start a new emacs daemon.
Display-related variables are stripped from the child
environment, so the daemon stays truly headless -- a pgtk daemon
that inherits DISPLAY/WAYLAND_DISPLAY connects to GTK right away
and dies when its first client frame fails."
  (let* ((name (string-trim (read-from-minibuffer "New emacs daemon name: "))))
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
When no daemon is running, offer to start one."
  (interactive)
  (let ((daemons (daemon-ctl--daemons)))
    (when (null daemons)
      (if (y-or-n-p "No running emacs daemons.  Start a new one? ")
          (daemon-ctl-new-daemon)
        (user-error "No running emacs daemons found")))
    (setq daemon-ctl--alist daemons)
    (when-let ((choice
                (completing-read
                 daemon-ctl-prompt
                 (daemon-ctl--completion-table (mapcar #'car daemons))
                 nil t nil
                 'daemon-ctl-history)))
      (when-let ((entry (assoc choice daemons)))
        (daemon-ctl--attach (cdr entry))))))


(defvar daemon-ctl-map
  (let ((map (make-sparse-keymap)))
    (define-key map "n" #'daemon-ctl-new-daemon)
    (define-key map "k" #'daemon-ctl-kill-daemon)
    map)
  "Keymap for `daemon-ctl' embark actions.")

(defun daemon-ctl-kill-daemon (target)
  "Kill the emacs daemon of candidate TARGET (embark action).

TARGET is the display string of a `daemon-ctl' candidate; the
corresponding daemon is told to kill itself.  Asks for
confirmation locally first, then refreshes the candidate list."
  (interactive "sDaemon to kill: ")
  (let ((socket (or (cdr (assoc target daemon-ctl--alist))
                    (user-error "No such emacs daemon: %s" target))))
    (when (yes-or-no-p (format "Kill emacs daemon %s? " (file-name-nondirectory socket)))
      (start-process "daemon-ctl-kill" "*daemon-ctl*"
                     daemon-ctl-emacsclient
                     "-s" socket "-e" "(save-buffers-kill-emacs)")
      (run-at-time 0 nil #'daemon-ctl))))

(with-eval-after-load 'embark
  (add-to-list 'embark-keymap-alist
               (cons daemon-ctl-category 'daemon-ctl-map)))

(provide 'daemon-ctl)
;;; daemon-ctl.el ends here
