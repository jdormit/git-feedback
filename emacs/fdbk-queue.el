;;; fdbk-queue.el --- What is waiting for your review  -*- lexical-binding: t; -*-

;; Author: Jeremy Dormitzer <jeremy.dormitzer@gmail.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (magit "4.0") (transient "0.6"))
;; Keywords: git tools vc

;;; Commentary:

;; `fdbk-queue' lists agent work and pull requests waiting for your
;; review in the repositories named by `fdbk-queue-repositories', grouped
;; by why they need you and ordered by `fdbk-queue-weights'.  From the
;; list you can start or resume a git-feedback review of an item, look
;; at its diff, open the pull request or jump to the agent's session.
;; As in Dired, `d', `z' and `c' flag items to dismiss, snooze or close
;; their review, and `x' acts on the flags.  `?' shows every command.  Set
;; `fdbk-queue-auto-refresh' to keep the list fresh while it is visible.
;;
;; The data comes from `fdbk queue --json'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'magit-section)
(require 'transient)
(require 'fdbk)

(declare-function opencode-open-session-by-id "emacs-opencode")

;;; Customization

(defcustom fdbk-queue-repositories nil
  "Local clones whose agent work and pull requests the queue lists."
  :type '(repeat directory)
  :group 'fdbk)

(defcustom fdbk-queue-days 7
  "Only agent sessions active within this many days count as agent work."
  :type 'natnum
  :group 'fdbk)

(defcustom fdbk-queue-weights
  '((agent-replied . 60)
    (requested-you . 50)
    (changed-since-review . 40)
    (new-agent-work . 40)
    (requested-team . 20)
    (teammate . 15)
    (familiar-file . 5)
    (approval . -10)
    (running . -30)
    (bot . -40)
    (day-old . 1))
  "Points each signal adds to an item's score.
Items are ordered by score within their group.  `familiar-file',
`approval' and `day-old' count once per file, approval or day, up to
`fdbk-queue-max-count'."
  :type '(alist :key-type symbol :value-type integer)
  :group 'fdbk)

(defcustom fdbk-queue-max-count 5
  "Most times a counted signal such as `familiar-file' adds to a score."
  :type 'natnum
  :group 'fdbk)

(defcustom fdbk-queue-auto-refresh nil
  "Whether to refresh the queue every `fdbk-queue-auto-refresh-interval'.
It is only refreshed while it is visible."
  :type 'boolean
  :group 'fdbk)

(defcustom fdbk-queue-auto-refresh-interval 30
  "Seconds between automatic refreshes of the queue."
  :type 'natnum
  :group 'fdbk)

(defcustom fdbk-queue-hidden-file (locate-user-emacs-file "fdbk-queue-hidden.eld")
  "File remembering items you dismissed or snoozed."
  :type 'file
  :group 'fdbk)

(defface fdbk-queue-flagged
  '((t :inherit error))
  "Face for the flag of an item about to be dismissed, snoozed or closed."
  :group 'fdbk)

(defface fdbk-queue-reason
  '((t :inherit font-lock-comment-face))
  "Face for the reasons an item is in the queue."
  :group 'fdbk)

(defface fdbk-queue-detail
  '((t :inherit shadow))
  "Face for an item's author, branch, age and size."
  :group 'fdbk)

;;; State

(defvar fdbk-queue--data nil
  "The last output of `fdbk queue --json'.")

(defvar fdbk-queue--error nil
  "Error text from the last failed refresh, if any.")

(defvar fdbk-queue--refreshing nil
  "Non-nil while a refresh is running.")

(defvar fdbk-queue--timer nil
  "Timer for `fdbk-queue-auto-refresh'.")

(defvar fdbk-queue--hidden nil
  "Alist of hidden item ids and why they are hidden.
Each value is (dismissed VERSION), hiding the item until its version
changes, or (snoozed UNTIL), hiding it until the time UNTIL.")

(defvar-local fdbk-queue--flags nil
  "Alist of item ids flagged in this buffer and their actions.
An action is `dismiss', `snooze' or `close'.")

(defconst fdbk-queue--buffer-name "*fdbk-queue*")

(defconst fdbk-queue--groups
  '((agent "Agent work")
    (re-review "Re-review")
    (requested "Requested from you")
    (team "Your team")
    (other "Everything else" t)
    (snoozed "Snoozed" t)
    (dismissed "Dismissed" t))
  "Groups in display order: (KEY TITLE HIDDEN).")

;;; Scoring

(defun fdbk-queue--age-days (item)
  "Return how many whole days ago ITEM was created or last updated."
  (let ((time (or (plist-get item :createdAt) (plist-get item :updatedAt))))
    (max 0 (floor (/ (float-time (time-subtract nil (date-to-time time))) 86400)))))

(defun fdbk-queue--signals (item)
  "Return ITEM's scoring signals as a list of (SIGNAL COUNT LABEL).
LABEL is nil for signals that are not worth showing."
  (let ((state (plist-get item :state))
        (count (lambda (n) (min n fdbk-queue-max-count)))
        (plural (lambda (n word) (format "%d %s%s" n word (if (= n 1) "" "s")))))
    (delq nil
          (list
           (pcase state
             ("agent-replied" '(agent-replied 1 "agent replied"))
             ("changed-since-review" '(changed-since-review 1 "changed since your review"))
             ((guard (equal (plist-get item :kind) "agent")) '(new-agent-work 1 "not reviewed yet")))
           (pcase (plist-get item :requested)
             ("you" '(requested-you 1 "requested from you"))
             ("team" '(requested-team 1 "requested from your team")))
           (when (plist-get item :authorOnTeam) '(teammate 1 "teammate"))
           (let ((n (or (plist-get item :familiarFiles) 0)))
             (when (> n 0)
               (list 'familiar-file (funcall count n)
                     (concat (funcall plural n "file") " you changed recently"))))
           (let ((n (or (plist-get item :approvals) 0)))
             (when (> n 0) (list 'approval (funcall count n) (funcall plural n "approval"))))
           (when (plist-get item :running) '(running 1 "agent still running"))
           (when (plist-get item :authorIsBot) '(bot 1 "bot"))
           (list 'day-old (funcall count (fdbk-queue--age-days item)) nil)))))

(defun fdbk-queue--score (item)
  "Return ITEM's priority score under `fdbk-queue-weights'."
  (cl-loop for (signal n) in (fdbk-queue--signals item)
           sum (* n (alist-get signal fdbk-queue-weights 0))))

(defun fdbk-queue--labels (item)
  "Return the labels explaining why ITEM is in the queue."
  (delq nil (mapcar #'caddr (fdbk-queue--signals item))))

;;; Hiding

(defun fdbk-queue--load-hidden ()
  "Read `fdbk-queue--hidden' from `fdbk-queue-hidden-file'."
  (setq fdbk-queue--hidden
        (when (file-readable-p fdbk-queue-hidden-file)
          (with-temp-buffer
            (insert-file-contents fdbk-queue-hidden-file)
            (ignore-errors (read (current-buffer)))))))

(defun fdbk-queue--save-hidden ()
  "Write `fdbk-queue--hidden' to `fdbk-queue-hidden-file'."
  (with-temp-file fdbk-queue-hidden-file
    (let ((print-length nil) (print-level nil))
      (prin1 fdbk-queue--hidden (current-buffer)))))

(defun fdbk-queue--dismissed-p (item)
  "Return non-nil if ITEM was dismissed and has not changed since."
  (pcase (alist-get (plist-get item :id) fdbk-queue--hidden nil nil #'equal)
    (`(dismissed ,version) (equal version (plist-get item :version)))))

(defun fdbk-queue--snoozed-until (item)
  "Return the time ITEM is snoozed until, or nil if it is not snoozed."
  (pcase (alist-get (plist-get item :id) fdbk-queue--hidden nil nil #'equal)
    (`(snoozed ,until) (and (time-less-p nil until) until))))

(defun fdbk-queue--hide (item how)
  "Hide ITEM.  HOW is (dismissed VERSION) or (snoozed UNTIL), or nil to show it."
  (setf (alist-get (plist-get item :id) fdbk-queue--hidden nil t #'equal) how))

(defun fdbk-queue--parse-duration (string)
  "Return the seconds in STRING, such as \"30m\", \"4h\", \"2d\" or \"1w\"."
  (unless (string-match "\\`\\s-*\\([0-9]+\\)\\s-*\\([mhdw]\\)\\s-*\\'" string)
    (user-error "Durations look like 30m, 4h, 2d or 1w"))
  (* (string-to-number (match-string 1 string))
     (pcase (match-string 2 string) ("m" 60) ("h" 3600) ("d" 86400) ("w" 604800))))

(defun fdbk-queue--flag-of (item)
  "Return the action ITEM is flagged for in this buffer, if any."
  (alist-get (plist-get item :id) fdbk-queue--flags nil nil #'equal))

(defun fdbk-queue--review-id (item)
  "Return the id of ITEM's open review, if it has one."
  (let ((review (plist-get item :review)))
    (if (stringp review) review (plist-get review :id))))

;;; Rendering

(defun fdbk-queue--group (item)
  "Return the key of the group ITEM belongs in."
  (cond ((fdbk-queue--dismissed-p item) 'dismissed)
        ((fdbk-queue--snoozed-until item) 'snoozed)
        ((equal (plist-get item :kind) "agent") 'agent)
        ((equal (plist-get item :state) "changed-since-review") 're-review)
        ((equal (plist-get item :requested) "you") 'requested)
        ((or (plist-get item :requested) (plist-get item :authorOnTeam)) 'team)
        (t 'other)))

(defun fdbk-queue--sort (items)
  "Sort ITEMS by score, then by most recently updated."
  (sort (copy-sequence items)
        (lambda (a b)
          (let ((sa (fdbk-queue--score a)) (sb (fdbk-queue--score b)))
            (if (= sa sb)
                (string> (plist-get a :updatedAt) (plist-get b :updatedAt))
              (> sa sb))))))

(defun fdbk-queue--age-label (item)
  "Return a short label for how long ago ITEM was updated."
  (let ((seconds (float-time (time-subtract nil (date-to-time (plist-get item :updatedAt))))))
    (cond ((< seconds 3600) (format "%dm" (/ seconds 60)))
          ((< seconds 86400) (format "%dh" (/ seconds 3600)))
          (t (format "%dd" (/ seconds 86400))))))

(defun fdbk-queue--detail (item)
  "Return where ITEM lives, its age and its size."
  (let ((size (plist-get item :size))
        (repo (car (last (split-string (plist-get item :repo) "/")))))
    (format "%-32s %4s %6s %6s"
            (truncate-string-to-width
             (if (equal (plist-get item :kind) "agent")
                 (format "%s %s" repo (file-name-nondirectory (directory-file-name (plist-get item :dir))))
               (format "%s#%d %s" repo (plist-get item :number) (plist-get item :author)))
             32)
            (fdbk-queue--age-label item)
            (format "+%d" (plist-get size :additions))
            (format "-%d" (plist-get size :deletions)))))

(defvar-keymap fdbk-queue-item-section-map
  :doc "Keymap for an item in the review queue."
  "RET" #'fdbk-queue-review
  "=" #'fdbk-queue-diff
  "o" #'fdbk-queue-browse
  "a" #'fdbk-queue-agent-session
  "m" #'fdbk-queue-magit-status
  "d" #'fdbk-queue-flag-dismiss
  "z" #'fdbk-queue-flag-snooze
  "c" #'fdbk-queue-flag-close
  "u" #'fdbk-queue-unflag
  "r" #'fdbk-queue-restore)

(defclass fdbk-queue-item-section (magit-section)
  ((keymap :initform 'fdbk-queue-item-section-map))
  "Magit section for an item in the review queue.")

(defclass fdbk-queue-group-section (magit-section) ()
  "Magit section for a group of items in the review queue.")

(defun fdbk-queue--insert-item (item)
  "Insert a line for ITEM."
  (magit-insert-section (fdbk-queue-item-section item)
    (insert (pcase (fdbk-queue--flag-of item)
              ('dismiss (propertize "D" 'font-lock-face 'fdbk-queue-flagged))
              ('snooze (propertize "Z" 'font-lock-face 'fdbk-queue-flagged))
              ('close (propertize "C" 'font-lock-face 'fdbk-queue-flagged))
              (_ " "))
            " " (truncate-string-to-width (plist-get item :title) 60 nil ?\s "…")
            "  " (propertize (fdbk-queue--detail item) 'font-lock-face 'fdbk-queue-detail))
    (when-let* ((labels (append (when-let* ((until (fdbk-queue--snoozed-until item)))
                                  (list (format-time-string "snoozed until %a %-d %b %H:%M" until)))
                                (fdbk-queue--labels item))))
      (insert "  " (propertize (string-join labels " · ") 'font-lock-face 'fdbk-queue-reason)))
    (insert "\n")))

(defun fdbk-queue--insert-header ()
  "Insert the status lines at the top of the queue."
  (let ((generated (plist-get fdbk-queue--data :generatedAt)))
    (insert (propertize "Review queue" 'font-lock-face 'magit-section-heading)
            (if generated (format-time-string "  updated %H:%M" (date-to-time generated)) "")
            (if fdbk-queue--refreshing "  refreshing…" "")
            "\n")
    (when fdbk-queue--error
      (insert (propertize (concat "Refresh failed: " fdbk-queue--error) 'font-lock-face 'error) "\n"))
    (dolist (warning (plist-get fdbk-queue--data :warnings))
      (insert (propertize warning 'font-lock-face 'warning) "\n"))
    (insert "\n")))

(defun fdbk-queue--item-at-point ()
  "Return the queue item at point, or signal a user error."
  (let ((section (magit-current-section)))
    (unless (cl-typep section 'fdbk-queue-item-section)
      (user-error "No queue item at point"))
    (oref section value)))

(defun fdbk-queue--section-key (section)
  "Return a key that finds SECTION again after a redraw, if it has one."
  (cond ((cl-typep section 'fdbk-queue-item-section) (cons 'item (plist-get (oref section value) :id)))
        ((cl-typep section 'fdbk-queue-group-section) (cons 'group (oref section value)))))

(defun fdbk-queue--place ()
  "Return where point is, for `fdbk-queue--goto-place'."
  (let ((section (magit-current-section)))
    (list :key (and section
                    (= (oref section start) (line-beginning-position))
                    (fdbk-queue--section-key section))
          :line (line-number-at-pos)
          :column (current-column))))

(defun fdbk-queue--find-section (key)
  "Return the visible section with KEY."
  (seq-find (lambda (s) (and (equal (fdbk-queue--section-key s) key)
                             (not (and (oref s parent) (oref (oref s parent) hidden)))))
            (append (oref magit-root-section children)
                    (seq-mapcat (lambda (g) (oref g children))
                                (oref magit-root-section children)))))

(defun fdbk-queue--goto-place (place)
  "Move to PLACE from `fdbk-queue--place'.
Go back to the same section if it is still visible, or else the same line."
  (if-let* ((section (and (plist-get place :key)
                          (fdbk-queue--find-section (plist-get place :key)))))
      (goto-char (oref section start))
    (goto-char (point-min))
    (forward-line (1- (plist-get place :line))))
  (move-to-column (plist-get place :column)))

(defun fdbk-queue--render (&optional at)
  "Redraw the queue buffer from `fdbk-queue--data', keeping folding.
Leave point on the item with id AT, or where it was before."
  (let ((inhibit-read-only t)
        (place (if at
                   (list :key (cons 'item at) :line (line-number-at-pos) :column 0)
                 (fdbk-queue--place)))
        (hidden (and magit-root-section
                     (mapcar (lambda (s) (cons (oref s value) (oref s hidden)))
                             (oref magit-root-section children))))
        (groups (seq-group-by #'fdbk-queue--group (plist-get fdbk-queue--data :items))))
    (setq fdbk-queue--flags
          (seq-filter (lambda (flag)
                        (seq-find (lambda (item) (equal (plist-get item :id) (car flag)))
                                  (plist-get fdbk-queue--data :items)))
                      fdbk-queue--flags))
    (erase-buffer)
    (magit-insert-section (fdbk-queue-root)
      (fdbk-queue--insert-header)
      (pcase-dolist (`(,key ,title ,hide) fdbk-queue--groups)
        (when-let* ((items (alist-get key groups)))
          (magit-insert-section (fdbk-queue-group-section key (alist-get key hidden hide))
            (magit-insert-heading (format "%s (%d)" title (length items)))
            (mapc #'fdbk-queue--insert-item (fdbk-queue--sort items))
            (insert "\n")))))
    (fdbk-queue--goto-place place)))

(defun fdbk-queue--render-buffer ()
  "Redraw the queue buffer, if it exists, keeping each window's place."
  (when-let* ((buffer (get-buffer fdbk-queue--buffer-name)))
    (let ((places (mapcar (lambda (window)
                            (with-selected-window window
                              (list window
                                    (count-lines (window-start) (line-beginning-position))
                                    (fdbk-queue--place))))
                          (get-buffer-window-list buffer nil t))))
      (with-current-buffer buffer (fdbk-queue--render))
      (pcase-dolist (`(,window ,lines-above ,place) places)
        (with-selected-window window
          (fdbk-queue--goto-place place)
          (set-window-start window
                            (save-excursion (forward-line (- lines-above)) (point))
                            t))))))

;;; Commands

(defun fdbk-queue--receive (data)
  "Show DATA from `fdbk queue --json'.
Forget hidden items that changed or are no longer snoozed, and items
that are gone unless DATA has warnings, which may mean they are missing."
  (let ((items (plist-get data :items))
        (complete (not (plist-get data :warnings))))
    (setq fdbk-queue--data data
          fdbk-queue--error nil
          fdbk-queue--refreshing nil
          fdbk-queue--hidden
          (seq-filter (lambda (entry)
                        (if-let* ((item (seq-find (lambda (i) (equal (plist-get i :id) (car entry)))
                                                  items)))
                            (memq (fdbk-queue--group item) '(dismissed snoozed))
                          (not complete)))
                      fdbk-queue--hidden))
    (fdbk-queue--save-hidden)
    (fdbk-queue--render-buffer)))

(defun fdbk-queue--fail (error)
  "Show ERROR from a failed refresh."
  (setq fdbk-queue--error error fdbk-queue--refreshing nil)
  (fdbk-queue--render-buffer))

(defun fdbk-queue-refresh ()
  "Fetch the queue again in the background."
  (interactive)
  (unless fdbk-queue-repositories
    (user-error "Set `fdbk-queue-repositories' to the clones the queue should look in"))
  (unless fdbk-queue--refreshing
    (setq fdbk-queue--refreshing t)
    (fdbk-queue--render-buffer)
    (let ((default-directory (expand-file-name "~/")))
      (condition-case err
          (fdbk--call-async
           (append (list "queue" "--days" (number-to-string fdbk-queue-days))
                   (mapcar #'expand-file-name fdbk-queue-repositories))
           #'fdbk-queue--receive
           #'fdbk-queue--fail)
        (error (fdbk-queue--fail (error-message-string err))))))
  (fdbk-queue--start-auto-refresh))

(defun fdbk-queue--auto-refresh ()
  "Refresh the queue if it is visible, or stop if it is gone or turned off."
  (if (and fdbk-queue-auto-refresh (get-buffer fdbk-queue--buffer-name))
      (when (and fdbk-queue-repositories (get-buffer-window fdbk-queue--buffer-name 'visible))
        (fdbk-queue-refresh))
    (fdbk-queue--stop-auto-refresh)))

(defun fdbk-queue--start-auto-refresh ()
  "Start refreshing the queue on a timer if `fdbk-queue-auto-refresh' is set."
  (when (and fdbk-queue-auto-refresh (not fdbk-queue--timer))
    (setq fdbk-queue--timer (run-with-timer fdbk-queue-auto-refresh-interval
                                            fdbk-queue-auto-refresh-interval
                                            #'fdbk-queue--auto-refresh))))

(defun fdbk-queue--stop-auto-refresh ()
  "Stop refreshing the queue on a timer."
  (when fdbk-queue--timer
    (cancel-timer fdbk-queue--timer)
    (setq fdbk-queue--timer nil)))

(defun fdbk-queue--start-review (item)
  "Start or resume a review of the agent work ITEM and show it."
  (let* ((default-directory (file-name-as-directory (plist-get item :dir)))
         (review (if-let* ((id (fdbk-queue--review-id item)))
                     (fdbk--call (list "show" "--review" id))
                   (fdbk--call (append (list "start" "--title" (plist-get item :title) "--")
                                       (plist-get item :spec))))))
    (fdbk--open-review review)))

(defun fdbk-queue-review ()
  "Start or resume a review of the item at point.
Returns the review buffer for agent work; pull requests are fetched in
the background."
  (interactive)
  (let ((item (fdbk-queue--item-at-point)))
    (if (equal (plist-get item :kind) "agent")
        (fdbk-queue--start-review item)
      (let ((default-directory (file-name-as-directory (plist-get item :dir))))
        (message "Fetching pull request %s..." (plist-get item :url))
        (fdbk--call-async (list "github" "start" (plist-get item :url)) #'fdbk--open-review)))))

(defun fdbk-queue-diff ()
  "Show the diff of the agent work at point without starting a review."
  (interactive)
  (let ((item (fdbk-queue--item-at-point)))
    (unless (equal (plist-get item :kind) "agent")
      (user-error "Use RET to review a pull request"))
    (let ((default-directory (file-name-as-directory (plist-get item :dir))))
      (fdbk--show-spec (plist-get item :spec)))))

(defun fdbk-queue-browse ()
  "Open the pull request at point in a browser."
  (interactive)
  (browse-url (or (plist-get (fdbk-queue--item-at-point) :url)
                  (user-error "Not a pull request"))))

(defun fdbk-queue-magit-status ()
  "Show the Magit status of the item's repository or worktree."
  (interactive)
  (magit-status-setup-buffer (plist-get (fdbk-queue--item-at-point) :dir)))

(defun fdbk-queue-agent-session (&optional choose)
  "Open the newest agent session that edited the item at point.
With a prefix argument, CHOOSE among every session that edited it."
  (interactive "P")
  (unless (fboundp 'opencode-open-session-by-id)
    (user-error "Opening sessions needs emacs-opencode"))
  (let* ((sessions (or (plist-get (fdbk-queue--item-at-point) :sessions)
                       (user-error "No agent session for this item")))
         (choices (mapcar (lambda (s)
                            (cons (format "%s  %s" (fdbk-queue--age-label s)
                                          (let ((title (plist-get s :title)))
                                            (if (string-empty-p title) (plist-get s :id) title)))
                                  s))
                          sessions))
         (session (if (and choose (cdr choices))
                      (cdr (assoc (completing-read "Session: " choices nil t) choices))
                    (car sessions))))
    (opencode-open-session-by-id (plist-get session :id) (plist-get session :directory))))

(defun fdbk-queue--forward-item ()
  "Move to the next visible item, if there is one."
  (let ((start (point)))
    (condition-case nil
        (progn (magit-section-forward)
               (while (not (cl-typep (magit-current-section) 'fdbk-queue-item-section))
                 (magit-section-forward)))
      (user-error (goto-char start)))))

(defun fdbk-queue--set-flag (action)
  "Flag the item at point for ACTION, or unflag it if ACTION is nil, and move on."
  (let ((id (plist-get (fdbk-queue--item-at-point) :id)))
    (setf (alist-get id fdbk-queue--flags nil t #'equal) action)
    (fdbk-queue--render id)
    (fdbk-queue--forward-item)))

(defun fdbk-queue-flag-dismiss ()
  "Flag the item at point to be dismissed until it changes.
\\<fdbk-queue-mode-map>\\[fdbk-queue-execute] dismisses flagged items."
  (interactive)
  (fdbk-queue--set-flag 'dismiss))

(defun fdbk-queue-flag-snooze ()
  "Flag the item at point to be snoozed.
\\<fdbk-queue-mode-map>\\[fdbk-queue-execute] snoozes flagged items."
  (interactive)
  (fdbk-queue--set-flag 'snooze))

(defun fdbk-queue-flag-close ()
  "Flag the review of the item at point to be closed.
\\<fdbk-queue-mode-map>\\[fdbk-queue-execute] closes flagged reviews."
  (interactive)
  (unless (fdbk-queue--review-id (fdbk-queue--item-at-point))
    (user-error "This item has no review"))
  (fdbk-queue--set-flag 'close))

(defun fdbk-queue-unflag ()
  "Remove the flag from the item at point and move on."
  (interactive)
  (fdbk-queue--set-flag nil))

(defun fdbk-queue-unflag-all ()
  "Remove every flag."
  (interactive)
  (setq fdbk-queue--flags nil)
  (fdbk-queue--render))

(defun fdbk-queue--next-unflagged ()
  "Return the id of the first unflagged item at or after point."
  (save-excursion
    (catch 'found
      (while t
        (let ((section (magit-current-section)))
          (when (and (cl-typep section 'fdbk-queue-item-section)
                     (not (fdbk-queue--flag-of (oref section value))))
            (throw 'found (plist-get (oref section value) :id))))
        (condition-case nil (magit-section-forward) (user-error (throw 'found nil)))))))

(defun fdbk-queue-execute ()
  "Dismiss, snooze and close the reviews of the flagged items, after asking."
  (interactive)
  (let* ((flagged (lambda (action)
                    (seq-filter (lambda (item) (eq (fdbk-queue--flag-of item) action))
                                (plist-get fdbk-queue--data :items))))
         (dismiss (funcall flagged 'dismiss))
         (snooze (funcall flagged 'snooze))
         (close (funcall flagged 'close))
         (plural (lambda (items &optional noun)
                   (format "%d %s%s" (length items) (or noun "item") (if (cdr items) "s" "")))))
    (unless (or dismiss snooze close) (user-error "No flagged items"))
    (when (and (or (not dismiss)
                   (y-or-n-p (format "Dismiss %s until %s? " (funcall plural dismiss)
                                     (if (cdr dismiss) "they change" "it changes"))))
               (or (not close)
                   (y-or-n-p (format "Close %s? " (funcall plural close "review")))))
      (let ((until (when snooze
                     (time-add nil (fdbk-queue--parse-duration
                                    (read-string (format-prompt "Snooze %s for (30m, 4h, 2d, 1w)" "1d"
                                                                (funcall plural snooze))
                                                 nil nil "1d"))))))
        (let ((at (fdbk-queue--next-unflagged))
              (closed (seq-filter #'fdbk-queue--close-review close)))
          (dolist (item dismiss)
            (fdbk-queue--hide item (list 'dismissed (plist-get item :version))))
          (dolist (item snooze)
            (fdbk-queue--hide item (list 'snoozed (time-convert until 'integer))))
          (when closed
            (setq fdbk-queue--data
                  (plist-put (copy-sequence fdbk-queue--data) :items
                             (seq-keep (lambda (item)
                                         (cond ((not (memq item closed)) item)
                                               ((equal (plist-get item :kind) "pull-request")
                                                (plist-put (copy-sequence item) :review nil))))
                                       (plist-get fdbk-queue--data :items)))))
          (setq fdbk-queue--flags
                (seq-remove (lambda (flag)
                              (seq-find (lambda (item) (equal (plist-get item :id) (car flag)))
                                        (append dismiss snooze closed)))
                            fdbk-queue--flags))
          (fdbk-queue--save-hidden)
          (fdbk-queue--render at)
          (when closed (fdbk-queue-refresh)))))))

(defun fdbk-queue--close-review (item)
  "Close ITEM's review and detach buffers showing it.
Return nil, after saying why, if it could not be closed."
  (let ((id (fdbk-queue--review-id item))
        (default-directory (file-name-as-directory (plist-get item :dir))))
    (condition-case err
        (progn
          (fdbk--call (list "close" "--review" id))
          (dolist (buffer (buffer-list))
            (with-current-buffer buffer
              (when (and fdbk-mode (equal fdbk--review-id id))
                (fdbk-mode -1))))
          t)
      (error (message "Could not close review %s: %s" id (error-message-string err))
             nil))))

(defun fdbk-queue-restore ()
  "Bring back the dismissed or snoozed item at point."
  (interactive)
  (let* ((item (fdbk-queue--item-at-point))
         (section (magit-current-section))
         (next (or (car (magit-section-siblings section 'next))
                   (car (magit-section-siblings section 'prev)))))
    (unless (memq (fdbk-queue--group item) '(dismissed snoozed))
      (user-error "This item is not dismissed or snoozed"))
    (fdbk-queue--hide item nil)
    (fdbk-queue--save-hidden)
    (fdbk-queue--render (and next (plist-get (oref next value) :id)))))

;;; Transient

;;;###autoload (autoload 'fdbk-queue-dispatch "fdbk-queue" nil t)
(transient-define-prefix fdbk-queue-dispatch ()
  "Review queue commands."
  [["Item"
    ("RET" "Review" fdbk-queue-review)
    ("=" "Diff agent work" fdbk-queue-diff)
    ("o" "Open pull request" fdbk-queue-browse)
    ("a" "Agent session" fdbk-queue-agent-session)
    ("m" "Magit status" fdbk-queue-magit-status)]
   ["Flag"
    ("d" "Flag to dismiss" fdbk-queue-flag-dismiss)
    ("z" "Flag to snooze" fdbk-queue-flag-snooze)
    ("c" "Flag to close review" fdbk-queue-flag-close)
    ("u" "Unflag" fdbk-queue-unflag)
    ("U" "Unflag all" fdbk-queue-unflag-all)
    ("x" "Act on flagged" fdbk-queue-execute)
    ("r" "Restore dismissed or snoozed" fdbk-queue-restore)]
   ["Queue"
    ("g" "Refresh" fdbk-queue-refresh)
    ("q" "Quit" quit-window)]])

;;; Mode

(defvar-keymap fdbk-queue-mode-map
  :doc "Keymap for `fdbk-queue-mode'."
  :parent magit-section-mode-map
  "?" #'fdbk-queue-dispatch
  "x" #'fdbk-queue-execute
  "U" #'fdbk-queue-unflag-all
  "g" #'fdbk-queue-refresh
  "q" #'quit-window)

(define-derived-mode fdbk-queue-mode magit-section-mode "Review Queue"
  "List agent work and pull requests waiting for your review.
\\{fdbk-queue-mode-map}
On an item:
\\{fdbk-queue-item-section-map}"
  (setq-local truncate-lines t)
  (unless fdbk-queue--hidden (fdbk-queue--load-hidden)))

(declare-function evil-define-key* "evil-core")
(declare-function evil-set-initial-state "evil-core")

(with-eval-after-load 'evil
  (evil-set-initial-state 'fdbk-queue-mode 'motion)
  (evil-define-key* 'motion fdbk-queue-mode-map
    (kbd "TAB") #'magit-section-toggle
    "?" #'fdbk-queue-dispatch
    "x" #'fdbk-queue-execute
    "U" #'fdbk-queue-unflag-all
    "gr" #'fdbk-queue-refresh
    "q" #'quit-window))

;;;###autoload
(defun fdbk-queue ()
  "Show agent work and pull requests waiting for your review."
  (interactive)
  (let ((buffer (get-buffer-create fdbk-queue--buffer-name)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'fdbk-queue-mode) (fdbk-queue-mode))
      (fdbk-queue--render))
    (pop-to-buffer-same-window buffer)
    (fdbk-queue-refresh)))

(provide 'fdbk-queue)
;;; fdbk-queue.el ends here
