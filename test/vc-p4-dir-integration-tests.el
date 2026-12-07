;;; vc-p4-dir-integration-tests.el --- Real P4 vc-dir listing -*- lexical-binding: t; -*-
(require 'vc-p4-integration-tests)
(require 'vc-dir)

(defun vc-p4-dir-test-entries ()
  "Return (NAME STATE CHANGE) for files listed in this vc-dir buffer."
  (let (entries)
    (ewoc-map (lambda (info)
                (unless (vc-dir-fileinfo->directory info)
                  (push (list (vc-dir-fileinfo->name info) (vc-dir-fileinfo->state info)
                              (vc-dir-fileinfo->extra info))
                        entries))
                nil)
              vc-ewoc)
    entries))

(defun vc-p4-dir-test-buffer (dir)
  "Return the vc-dir buffer showing DIR."
  (cl-find-if (lambda (buffer)
                (and (buffer-live-p buffer)
                     (equal (buffer-local-value 'default-directory buffer) dir)))
              vc-dir-buffers))

(defun vc-p4-dir-test-new-change (dir description file)
  "Create a pending changelist with DESCRIPTION, reopen FILE into it in DIR.
Return the changelist number."
  (let* ((spec (format "Change: new\nDescription: %s\n" description))
         (output (with-temp-buffer
                   (insert spec)
                   (call-process-region (point-min) (point-max) vc-p4-program
                                        t t nil "change" "-i")
                   (buffer-string))))
    (string-match "Change \\([0-9]+\\) created" output)
    (let ((change (match-string 1 output)))
      (vc-p4--run dir "reopen" "-c" change (vc-p4--escape file))
      change)))

(ert-deftest vc-p4-real-dir-lists-opened-files-with-changelists ()
  (let* ((dir (file-name-as-directory (getenv "VC_P4_TEST_ROOT")))
         (opened (expand-file-name "opened.txt" dir))
         (vc-handled-backends '(P4))
         (change (vc-p4-dir-test-new-change dir "fix parser\n\tsecond line" opened))
         buffer)
    (unwind-protect
        (progn
          ;; Cold start: no cached workspace data for the directory.
          (clrhash vc-p4--metadata)
          (should-not (vc-responsible-backend dir t))
          (vc-dir dir)
          ;; The lookup finishes in the background, then vc-dir opens.
          (let ((deadline (+ (float-time) 10)))
            (while (and (not (setq buffer (vc-p4-dir-test-buffer dir)))
                        (< (float-time) deadline))
              (accept-process-output nil 0.01)))
          (should buffer)
          (vc-p4-integration-drain)
          (with-current-buffer buffer
            (let ((entries (vc-p4-dir-test-entries)))
              (dolist (expected `(("added.txt" added "default")
                                  ("conflict.txt" conflict "default")
                                  ("deleted.txt" removed "default")
                                  ("moved.txt" removed "default")
                                  ("renamed.txt" added "default")
                                  ("opened.txt" edited ,change)))
                (should (member expected entries)))
              (should-not (assoc "clean.txt" entries)))
            (let ((text (buffer-string)))
              (should (string-match-p (format "Changelists: @%s (1) fix parser$" change) text))
              (should (string-match-p "^ +default ([0-9]+)$" text))
              (should (string-match-p (format "opened\\.txt  @%s fix parser$" change) text))
              (should (string-match-p "added\\.txt  default$" text)))
            ;; Unmarked, VC commands act on the file at point.
            (goto-char (point-min))
            (search-forward "opened.txt")
            (should (equal (vc-deduce-fileset) (list 'P4 (list opened))))
            (vc-p4-dir-mark-change change)
            (forward-line -1)
            (should (equal (vc-deduce-fileset) (list 'P4 (list opened))))
            ;; A newer refresh silently supersedes a running one.
            (let ((messages-before (with-current-buffer "*Messages*" (buffer-size))))
              (vc-dir-refresh-files '("opened.txt"))
              (vc-dir-refresh-files '("opened.txt"))
              (vc-p4-integration-drain)
              (should-not (with-current-buffer "*Messages*"
                            (string-match-p "status failed"
                                            (buffer-substring (1+ messages-before)
                                                              (point-max))))))
            (should (member (list "opened.txt" 'edited change) (vc-p4-dir-test-entries)))))
      (when (buffer-live-p buffer) (kill-buffer buffer))
      (vc-p4--run dir "reopen" "-c" "default" (vc-p4--escape opened))
      (vc-p4--run dir "change" "-d" change))))

;; Pick a pending changelist; vc-dir on the workspace root then lists
;; only that changelist's files, until plain vc-dir clears the filter.
(ert-deftest vc-p4-real-dir-change-shows-one-changelist ()
  (let* ((dir (file-name-as-directory (getenv "VC_P4_TEST_ROOT")))
         (opened (expand-file-name "opened.txt" dir))
         (vc-handled-backends '(P4))
         (change (vc-p4-dir-test-new-change dir "fix parser\n\tsecond line" opened))
         candidates buffer)
    (unwind-protect
        (progn
          (clrhash vc-p4--metadata)
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (_prompt collection &rest _)
                       (setq candidates (mapcar #'car collection))
                       (format "@%s  fix parser" change))))
            (let ((default-directory dir)) (vc-p4-dir-change))
            (let ((deadline (+ (float-time) 10)))
              (while (and (not (setq buffer (vc-p4-dir-test-buffer dir)))
                          (< (float-time) deadline))
                (accept-process-output nil 0.01))))
          (should buffer)
          (should (member "all" candidates))
          (should (member "default" candidates))
          (should (member (format "@%s  fix parser" change) candidates))
          (vc-p4-integration-drain)
          (with-current-buffer buffer
            (should (equal (vc-p4-dir-test-entries) `(("opened.txt" edited ,change))))
            (should (string-match-p (format "Changelist: @%s (1) fix parser$" change)
                                    (buffer-string)))
            ;; A resync of another changelist's file does not add it.
            (vc-dir-resynch-file (expand-file-name "added.txt" dir))
            (vc-p4-integration-drain)
            (should-not (assoc "added.txt" (vc-p4-dir-test-entries))))
          ;; Plain vc-dir shows every opened file again.
          (vc-dir dir 'P4)
          (vc-p4-integration-drain)
          (with-current-buffer buffer
            (should (assoc "added.txt" (vc-p4-dir-test-entries)))
            (should (string-match-p "Changelists: " (buffer-string)))))
      (when (buffer-live-p buffer)
        (let ((kill-buffer-query-functions nil)) (kill-buffer buffer)))
      (vc-p4--run dir "reopen" "-c" "default" (vc-p4--escape opened))
      (vc-p4--run dir "change" "-d" change))))

;; A Git repository enclosing the workspace (e.g. dotfiles in ~) must not
;; win just because P4 answers later.
(ert-deftest vc-p4-real-dir-prefers-workspace-inside-git ()
  (let* ((dir (file-name-as-directory (getenv "VC_P4_TEST_ROOT")))
         (outer (file-name-directory (directory-file-name dir)))
         (git (expand-file-name ".git" outer))
         (vc-handled-backends '(Git P4))
         buffer)
    (call-process "git" nil nil nil "init" "-q" outer)
    (unwind-protect
        (progn
          (clrhash vc-p4--metadata)
          (vc-dir dir)
          (let ((deadline (+ (float-time) 10)))
            (while (and (not (setq buffer (vc-p4-dir-test-buffer dir)))
                        (< (float-time) deadline))
              (accept-process-output nil 0.01)))
          (should buffer)
          (should (eq (buffer-local-value 'vc-dir-backend buffer) 'P4))
          (vc-p4-integration-drain))
      (when (buffer-live-p buffer)
        (let ((kill-buffer-query-functions nil)) (kill-buffer buffer)))
      (delete-directory git t))))

(ert-deftest vc-p4-real-dir-outside-view-is-empty ()
  (let* ((dir (file-name-as-directory
               (expand-file-name "excluded" (getenv "VC_P4_TEST_ROOT"))))
         buffer)
    (make-directory dir t)
    (unwind-protect
        (progn
          (setq buffer (vc-dir dir 'P4))
          (vc-p4-integration-drain)
          (with-current-buffer buffer
            (should-not (vc-p4-dir-test-entries))
            (should-not mode-line-process)))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(provide 'vc-p4-dir-integration-tests)
