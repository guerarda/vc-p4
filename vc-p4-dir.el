;;; vc-p4-dir.el --- P4 opened files in vc-dir -*- lexical-binding: t; -*-

;;; Commentary:
;; List opened files with their pending changelist.  One `fstat -Ro'
;; covers the directory; `describe -s' adds numbered changelist
;; descriptions.  Both run asynchronously.

;;; Code:
(require 'cl-lib)
(require 'vc-p4)
(require 'vc-dir)

(defvar-local vc-p4-dir--job nil "Running status job of a vc-dir process buffer.")
(defvar-local vc-p4-dir--descriptions nil
  "Alist of (CHANGE . DESCRIPTION) for numbered changelists in a vc-dir buffer.")
(defvar-local vc-p4-dir--filter nil
  "Pending changelist this vc-dir buffer is limited to, or nil for all.")
(defvar vc-p4-dir--requested nil "Changelist filter for the `vc-dir' being opened.")

(defun vc-p4-dir--state (record)
  "Return the VC state of fstat RECORD without reading file contents."
  (let ((action (alist-get 'action record))
        (have (alist-get 'haveRev record))
        (head (alist-get 'headRev record)))
    (cond ((member action '("add" "move/add")) 'added)
          ((member action '("delete" "move/delete")) 'removed)
          ((and (assq 'unresolved record)
                (not (equal (alist-get 'unresolved record) "0"))) 'conflict)
          ((not (file-exists-p (alist-get 'clientFile record))) 'missing)
          (action 'edited)
          ((and have head (< (string-to-number have) (string-to-number head)))
           'needs-update)
          (t 'up-to-date))))

(defun vc-p4-dir--label (change)
  "Return the display label of pending CHANGE."
  (if (equal change "default") "default" (concat "@" change)))

(defun vc-p4-dir--buffer (process-buffer)
  "Return the vc-dir buffer whose status runs in PROCESS-BUFFER."
  (cl-find-if (lambda (buffer)
                (and (buffer-live-p buffer)
                     (eq (buffer-local-value 'vc-dir-process-buffer buffer)
                         process-buffer)))
              vc-dir-buffers))

(defun vc-p4-dir--describe (dir changes callback)
  "Call CALLBACK with descriptions of numbered CHANGES, querying from DIR."
  (if (null changes) (funcall callback nil)
    (apply #'vc-p4--run-async dir
           (lambda (result)
             (funcall callback
                      (when (eq (plist-get result :status) 'success)
                        ;; Descriptions are optional; never block the listing.
                        (ignore-errors
                         (mapcar (lambda (record)
                                  (cons (alist-get 'change record)
                                        (string-trim (or (alist-get 'desc record) ""))))
                                (vc-p4--parse-json (plist-get result :stdout)))))))
           "-Mj" "-ztag" "describe" "-s" changes)))

(defun vc-p4-dir-status-files (dir files update-function)
  "Report opened files under DIR, or FILES, to UPDATE-FUNCTION asynchronously.
Each entry's extra is its pending changelist: \"default\" or a number."
  (when-let* ((old vc-p4-dir--job))
    ;; Clear first: cancellation delivers the old callback immediately.
    (setq vc-p4-dir--job nil)
    (vc-p4--cancel old))
  (let* ((process-buffer (current-buffer))
         (dir (file-name-as-directory (expand-file-name dir)))
         (specs (if files
                    (mapcar (lambda (file) (vc-p4--escape (expand-file-name file dir))) files)
                  (list "-Ro" (concat (vc-p4--escape dir) "..."))))
         job)
    (setq job
          (apply
           #'vc-p4--run-async dir
           (lambda (result)
             (when (and (buffer-live-p process-buffer)
                        (eq job (buffer-local-value 'vc-p4-dir--job process-buffer)))
               (condition-case err
                   (progn
                     (unless (eq (plist-get result :status) 'success)
                       (signal 'vc-p4-error
                               (list (string-trim (concat (plist-get result :stdout)
                                                          (or (plist-get result :detail) ""))))))
                     (let* ((records (cl-remove-if-not
                                      (lambda (record) (alist-get 'clientFile record))
                                      (vc-p4--parse-json (plist-get result :stdout))))
                            (entries (mapcar (lambda (record)
                                               (list (file-relative-name
                                                      (alist-get 'clientFile record) dir)
                                                     (vc-p4-dir--state record)
                                                     (alist-get 'change record)))
                                             records))
                            (numbered (delete-dups
                                       (cl-remove-if-not
                                        (lambda (change) (string-match-p "\\`[0-9]+\\'" change))
                                        (delq nil (mapcar #'cl-third entries))))))
                       (vc-p4-dir--describe
                        dir numbered
                        (lambda (descriptions)
                          (when (eq job (buffer-local-value 'vc-p4-dir--job process-buffer))
                            (vc-p4-dir--deliver process-buffer entries descriptions
                                                update-function))))))
                 (error
                  (message "P4 vc-dir status failed: %s" (error-message-string err))
                  (funcall update-function nil nil)))))
           "-Mj" "-ztag" "fstat" specs))
    (setq vc-p4-dir--job job)))

(defun vc-p4-dir--deliver (process-buffer entries descriptions update-function)
  "Give ENTRIES to UPDATE-FUNCTION, then show DESCRIPTIONS in the header.
PROCESS-BUFFER identifies the vc-dir buffer."
  (with-current-buffer process-buffer (setq vc-p4-dir--job nil))
  (let ((buffer (vc-p4-dir--buffer process-buffer)))
    (when buffer
      (with-current-buffer buffer
        (dolist (description descriptions)
          (setf (alist-get (car description) vc-p4-dir--descriptions nil nil #'equal)
                (cdr description)))))
    (funcall update-function entries nil)
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (ewoc-set-hf vc-ewoc (vc-dir-headers 'P4 default-directory) "")))))

(defun vc-p4-dir--changes ()
  "Return (CHANGE . COUNT) for opened files listed in this vc-dir buffer."
  (let (counts)
    (when (bound-and-true-p vc-ewoc)
      (ewoc-map (lambda (info)
                  (let ((change (vc-dir-fileinfo->extra info)))
                    (when (and (stringp change) (not (vc-dir-fileinfo->directory info))
                               (not (memq (vc-dir-fileinfo->state info) '(up-to-date needs-update))))
                      (cl-incf (alist-get change counts 0 nil #'equal))))
                  nil)
                vc-ewoc))
    ;; Numbered changelists in order, then default.
    (sort counts (lambda (a b)
                   (cond ((equal (car a) "default") nil)
                         ((equal (car b) "default") t)
                         (t (< (string-to-number (car a)) (string-to-number (car b)))))))))

(defun vc-p4-dir--summary (change)
  "Return the first line of CHANGE's description, or nil."
  (when-let* ((description (cdr (assoc change vc-p4-dir--descriptions))))
    (car (split-string description "\n"))))

(defun vc-p4-dir-extra-headers (_dir)
  "List pending changelists of the listed files; each label marks its files."
  (let* ((filter vc-p4-dir--filter)
         (changes (if filter
                      (list (cons filter (or (cdr (assoc filter (vc-p4-dir--changes))) 0)))
                    (vc-p4-dir--changes)))
         (title (if filter "Changelist: " "Changelists: ")))
    (if (null changes) ""
      (concat
       (propertize title 'face 'vc-dir-header)
       (mapconcat
        (lambda (entry)
          (let ((summary (vc-p4-dir--summary (car entry))))
            (concat (buttonize (vc-p4-dir--label (car entry))
                               #'vc-p4-dir-mark-change (car entry)
                               "Mark this changelist's files")
                    (propertize (format " (%d)%s" (cdr entry)
                                        (if summary (concat " " summary) ""))
                                'face 'vc-dir-header-value))))
        changes
        (concat "\n" (make-string (length title) ?\s)))
       "\n"))))

(defun vc-p4-dir-printer (info)
  "Print INFO like the default printer, followed by its changelist."
  (vc-default-dir-printer 'P4 info)
  (let ((change (vc-dir-fileinfo->extra info)))
    (when (and (stringp change) (not (vc-dir-fileinfo->directory info)))
      (let ((summary (vc-p4-dir--summary change)))
        (insert "  " (propertize (concat (vc-p4-dir--label change)
                                         (if summary (concat " " summary) ""))
                                 'face 'shadow))))))

(defun vc-p4-dir-status-fileinfo-extra (file)
  "Return the pending changelist of FILE from cached metadata."
  (alist-get 'change (vc-p4--stat (expand-file-name file))))

(defun vc-p4-dir-mark-change (change)
  "Mark the listed files opened in pending CHANGE."
  (interactive
   (let* ((changes (mapcar #'car (vc-p4-dir--changes)))
          (node (ewoc-locate vc-ewoc))
          (info (and node (ewoc-data node)))
          (default (and info (member (vc-dir-fileinfo->extra info) changes)
                        (vc-dir-fileinfo->extra info))))
     (unless changes (user-error "No opened files listed"))
     (list (completing-read (format-prompt "Mark changelist" default)
                            changes nil t nil nil default))))
  (unless (derived-mode-p 'vc-dir-mode) (user-error "Not in a vc-dir buffer"))
  (ewoc-map (lambda (info)
              (when (and (not (vc-dir-fileinfo->directory info))
                         (equal (vc-dir-fileinfo->extra info) change))
                (setf (vc-dir-fileinfo->marked info) t)
                t))
            vc-ewoc))

(defun vc-p4-dir--root (dir)
  "Return DIR's P4 root, or `pending' while its lookup runs."
  (with-temp-buffer
    (or (vc-p4-root dir) (and (eq vc-p4-status 'pending) 'pending))))

(defun vc-p4-dir--filter-update (args)
  "Limit `vc-dir-update' ARGS to the buffer's changelist filter.
Listed files that left the changelist are removed."
  (let* ((buffer (nth 1 args))
         (change (and (buffer-live-p buffer)
                      (buffer-local-value 'vc-p4-dir--filter buffer))))
    (if (not change) args
      (let (keep gone)
        (dolist (entry (car args))
          (if (equal (nth 2 entry) change) (push entry keep) (push (car entry) gone)))
        (when gone
          (with-current-buffer buffer
            (ewoc-filter vc-ewoc (lambda (info)
                                   (or (vc-dir-fileinfo->directory info)
                                       (not (member (vc-dir-fileinfo->name info) gone)))))))
        (cons (nreverse keep) (cdr args))))))
(advice-add 'vc-dir-update :filter-args #'vc-p4-dir--filter-update)

(defun vc-p4-dir--open (original dir backend)
  "Call ORIGINAL on DIR and BACKEND, then apply the requested changelist filter."
  (let* ((change vc-p4-dir--requested)
         (buffer (funcall original dir backend)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer (setq vc-p4-dir--filter change)))
    buffer))

(defun vc-p4-dir--backend (dir root)
  "Return P4, or another backend whose root for DIR is deeper than ROOT."
  (let* ((other (let ((vc-handled-backends (remq 'P4 vc-handled-backends)))
                  (vc-responsible-backend dir t)))
         (other-root (and other (vc-call-backend other 'responsible-p dir))))
    (if (and (stringp other-root)
             (> (length (expand-file-name other-root)) (length (expand-file-name root))))
        other
      'P4)))

(defun vc-p4-dir--open-when-known (original dir deadline)
  "Call ORIGINAL on DIR once its P4 lookup settles, until DEADLINE."
  (pcase (vc-p4-dir--root dir)
    ('pending
     (if (> (float-time) deadline)
         (message "P4 workspace lookup for %s timed out" dir)
       (run-at-time 0.05 nil #'vc-p4-dir--open-when-known original dir deadline)))
    ('nil (vc-p4-dir--open original dir nil))
    (root (vc-p4-dir--open original dir (vc-p4-dir--backend dir root)))))

(defun vc-p4-dir--vc-dir (original dir &optional backend)
  "Open ORIGINAL's vc-dir on DIR after a pending P4 lookup, without waiting.
Workspace mappings come from the server, so P4 can be unknown when
`vc-dir' picks a backend, and an enclosing repository would win."
  (if (or backend (not (eq (vc-p4-dir--root dir) 'pending)))
      (vc-p4-dir--open original dir backend)
    (message "Looking up P4 workspace for %s..." dir)
    (vc-p4-dir--open-when-known original dir (+ (float-time) vc-p4-command-timeout))))

(defun vc-p4-dir--choose (root records)
  "Prompt for one of the pending changelist RECORDS, then show it from ROOT."
  (let* ((candidates
          (append '(("all") ("default" . "default"))
                  (mapcar (lambda (record)
                            (let ((change (alist-get 'change record)))
                              (cons (format "@%s  %s" change
                                            (car (split-string
                                                  (string-trim (or (alist-get 'desc record) ""))
                                                  "\n")))
                                    change)))
                          records)))
         (choice (completing-read "Pending changelist: " candidates nil t))
         (vc-p4-dir--requested (cdr (assoc choice candidates))))
    (vc-dir root 'P4)))

(defun vc-p4-dir--pick (dir deadline)
  "List DIR's pending changelists once its P4 lookup settles, until DEADLINE."
  (pcase (vc-p4-dir--root dir)
    ('pending
     (if (> (float-time) deadline)
         (message "P4 workspace lookup for %s timed out" dir)
       (run-at-time 0.05 nil #'vc-p4-dir--pick dir deadline)))
    ('nil (message "Not in a P4 workspace: %s" dir))
    (root
     (let ((client (alist-get 'clientName (car (vc-p4--cached dir '("info"))))))
       (vc-p4--run-async
        root
        (lambda (result)
          (if (not (eq (plist-get result :status) 'success))
              (message "P4 pending changelists failed: %s"
                       (string-trim (or (plist-get result :stdout) "")))
            (let ((records (ignore-errors (vc-p4--parse-json (plist-get result :stdout)))))
              ;; Prompt outside the process callback.
              (run-at-time 0 nil #'vc-p4-dir--choose root records))))
        "-Mj" "-ztag" "changes" "-l" "-s" "pending" "-c" client)))))

(defun vc-p4-dir-change ()
  "Pick a pending changelist and list its opened files in vc-dir.
The listing covers the whole workspace.  Plain `vc-dir' shows all again."
  (interactive)
  (message "Looking up pending changelists...")
  (vc-p4-dir--pick (expand-file-name default-directory)
                   (+ (float-time) vc-p4-command-timeout)))

(provide 'vc-p4-dir)
;;; vc-p4-dir.el ends here
