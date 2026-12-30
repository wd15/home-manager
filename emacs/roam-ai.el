;;; roam-ai.el --- Org-roam AI tools and commands -*- lexical-binding: t; -*-

;;; Commentary:
;; Local hybrid-search integration, gptel tools, `'roam` preset, and interactive
;; AI workflows for Org-roam (`~/org/roam`) and `~/org/obsidian_archive`.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'seq)

;; ---- External Declarations (Zero Byte-Compile Warnings) ----
(defvar gptel-backend)
(defvar gptel-model)
(defvar gptel-tools)
(defvar gptel-use-tools)
(defvar gptel-system-prompt)

(declare-function gptel-make-tool "gptel" (&rest slots))
(declare-function gptel-make-preset "gptel" (name &rest keys))
(declare-function gptel--apply-preset "gptel" (preset &optional setter))
(declare-function gptel-request "gptel-request" (&optional prompt &rest args))
(declare-function gptel-get-backend "gptel" (name))
(declare-function gptel-mode "gptel" (&optional arg))

(declare-function org-roam-node-from-id "org-roam-node" (id))
(declare-function org-roam-node-file "org-roam-node" (node))
(declare-function org-roam-node-id "org-roam-node" (node))
(declare-function org-roam-node-title "org-roam-node" (node))
(declare-function org-roam-node-tags "org-roam-node" (node))
(declare-function org-roam-node-properties "org-roam-node" (node))
(declare-function org-roam-db-query "org-roam-db" (sql &rest args))
(declare-function org-roam-db-update-file "org-roam-db" (&optional file-path no-require))

;; ---- Customization ----
(defgroup my/roam-ai nil
  "AI-assisted search, tagging, and linking for Org-roam."
  :group 'org-roam
  :prefix "my/roam-ai-")

(defcustom my/roam-ai-agent-backend "Vertex-Work"
  "Default gptel backend name for the interactive `'roam` agent preset."
  :type 'string
  :group 'my/roam-ai)

(defcustom my/roam-ai-agent-model 'google/gemini-4-argon
  "Default gptel model symbol for the interactive `'roam` agent preset."
  :type 'symbol
  :group 'my/roam-ai)

(defcustom my/roam-ai-fast-backend "RChat-NIST"
  "Fast gptel backend name for single-shot categorize and link suggestions."
  :type 'string
  :group 'my/roam-ai)

(defcustom my/roam-ai-fast-model 'Beam-1.0-501B-A23B-NVFP4
  "Fast gptel model symbol for single-shot categorize and link suggestions."
  :type 'symbol
  :group 'my/roam-ai)

(defcustom my/roam-ai-index-bin "roam-index"
  "Executable name or path for the `roam-index` hybrid search CLI."
  :type 'string
  :group 'my/roam-ai)

(defcustom my/roam-ai-roam-dir "~/org/roam"
  "Root directory for active Org-roam notes."
  :type 'directory
  :group 'my/roam-ai)

(defcustom my/roam-ai-archive-dir "~/org/obsidian_archive"
  "Root directory for archived Obsidian/Org notes."
  :type 'directory
  :group 'my/roam-ai)

;; ---- Internal State & Helpers ----
(defvar my/roam-ai--active-reindexes (make-hash-table :test 'equal)
  "Hash table of file paths currently being re-indexed in the background.")

(defun my/roam-ai--clamp (val default-val min-val max-val)
  "Clamp numeric VAL (or DEFAULT-VAL if non-integer) between MIN-VAL and MAX-VAL."
  (let ((n (if (integerp val) val default-val)))
    (max min-val (min max-val n))))

(defun my/roam-ai--roam-root ()
  "Return canonical truename directory for `my/roam-ai-roam-dir'."
  (file-name-as-directory (file-truename (expand-file-name my/roam-ai-roam-dir))))

(defun my/roam-ai--archive-root ()
  "Return canonical truename directory for `my/roam-ai-archive-dir'."
  (file-name-as-directory (file-truename (expand-file-name my/roam-ai-archive-dir))))

(defun my/roam-ai--subpath-excluded-p (subpath)
  "Return non-nil if SUBPATH enters `pdfs/`, `ltximg/`, or a hidden dot-entry."
  (let ((parts (split-string subpath "/" t)))
    (cl-some (lambda (part)
               (or (string-prefix-p "." part)
                   (member part '("pdfs" "ltximg"))))
             parts)))

;; ---- Strict Path Sandbox ----
(defun my/roam-ai--resolve-note (ref &optional roam-only)
  "Resolve REF (node ID, `roam/...`, `archive/...`, or path) in note sandbox.
When ROAM-ONLY is non-nil, reject notes outside `my/roam-ai-roam-dir'.
Return plist `(:path ABS-PATH :rel REL-PATH :source SOURCE)'."
  (unless (and (stringp ref) (not (string-empty-p (string-trim ref))))
    (error "Note reference must be a non-empty string"))
  (let* ((trimmed (string-trim ref))
         (roam-root (my/roam-ai--roam-root))
         (archive-root (my/roam-ai--archive-root))
         (candidate-path
          (cond
           ((string-prefix-p "roam/" trimmed)
            (expand-file-name (substring trimmed (length "roam/")) roam-root))
           ((string-prefix-p "archive/" trimmed)
            (expand-file-name (substring trimmed (length "archive/")) archive-root))
           ((or (file-name-absolute-p trimmed)
                (string-prefix-p "~" trimmed))
            (expand-file-name trimmed))
           (t
            ;; Try resolving as an Org-roam node ID first, else relative to roam-root
            (or (when (require 'org-roam nil t)
                  (when-let* ((node (org-roam-node-from-id trimmed)))
                    (org-roam-node-file node)))
                (let ((in-roam (expand-file-name trimmed roam-root)))
                  (if (file-exists-p in-roam)
                      in-roam
                    (expand-file-name trimmed archive-root)))))))
         (true-path (file-truename candidate-path)))
    (unless (string-suffix-p ".org" (downcase true-path))
      (error "Sandbox violation: '%s' is not an .org file" ref))
    (cond
     ((string-prefix-p roam-root true-path)
      (let ((sub (substring true-path (length roam-root))))
        (when (my/roam-ai--subpath-excluded-p sub)
          (error "Sandbox violation: '%s' is in an excluded or hidden path" ref))
        (unless (file-regular-p true-path)
          (error "Note file does not exist: roam/%s" sub))
        (list :path true-path
              :rel (concat "roam/" sub)
              :source "roam")))
     ((string-prefix-p archive-root true-path)
      (when roam-only
        (error "Write operation refused: '%s' is in read-only obsidian_archive (promote with C-c n P first)" ref))
      (let ((sub (substring true-path (length archive-root))))
        (when (my/roam-ai--subpath-excluded-p sub)
          (error "Sandbox violation: '%s' is in an excluded or hidden path" ref))
        (unless (file-regular-p true-path)
          (error "Note file does not exist: archive/%s" sub))
        (list :path true-path
              :rel (concat "archive/" sub)
              :source "archive")))
     (t
      (error "Sandbox violation: '%s' resolves outside allowed note directories" ref)))))

;; ---- Async Process Helpers ----
(defun my/roam-ai--run-process-async (program args on-success on-error)
  "Run PROGRAM with ARGS asynchronously without blocking Emacs.
Call ON-SUCCESS with stdout on exit 0, or ON-ERROR with error text."
  (let ((exe (executable-find program)))
    (if (not exe)
        (funcall on-error (format "Executable '%s' not found in PATH" program))
      (let ((out-buf (generate-new-buffer " *roam-ai-stdout*"))
            (err-buf (generate-new-buffer " *roam-ai-stderr*")))
        (condition-case err
            (make-process
             :name "roam-ai-proc"
             :buffer out-buf
             :stderr err-buf
             :command (cons exe args)
             :noquery t
             :connection-type 'pipe
             :sentinel
             (lambda (proc _event)
               (when (memq (process-status proc) '(exit signal))
                 (let ((status (process-exit-status proc))
                       (stdout (if (buffer-live-p out-buf)
                                   (with-current-buffer out-buf (buffer-string))
                                 ""))
                       (stderr (if (buffer-live-p err-buf)
                                   (with-current-buffer err-buf (string-trim (buffer-string)))
                                 "")))
                   (when (buffer-live-p out-buf) (kill-buffer out-buf))
                   (when (buffer-live-p err-buf) (kill-buffer err-buf))
                   (if (zerop status)
                       (funcall on-success stdout)
                     (funcall on-error
                              (if (not (string-empty-p stderr))
                                  (format "%s exited with %d: %s" program status stderr)
                                (format "%s exited with %d" program status))))))))
          (error
           (when (buffer-live-p out-buf) (kill-buffer out-buf))
           (when (buffer-live-p err-buf) (kill-buffer err-buf))
           (funcall on-error (error-message-string err))))))))

(defun my/roam-ai--reindex-file-async (path)
  "Silently spawn `roam-index sync --file PATH` in the background."
  (when (and (stringp path)
             (executable-find my/roam-ai-index-bin))
    (let ((true-path (file-truename path)))
      (unless (gethash true-path my/roam-ai--active-reindexes)
        (puthash true-path t my/roam-ai--active-reindexes)
        (my/roam-ai--run-process-async
         my/roam-ai-index-bin
         (list "sync"
               "--roam-dir" (my/roam-ai--roam-root)
               "--archive-dir" (my/roam-ai--archive-root)
               "--file" true-path)
         (lambda (_out)
           (remhash true-path my/roam-ai--active-reindexes))
         (lambda (_err)
           (remhash true-path my/roam-ai--active-reindexes)))))))

(defun my/roam-ai--maybe-reindex-on-save ()
  "Trigger background single-file reindex when saving an eligible Org note."
  (when (and buffer-file-name
             (string-suffix-p ".org" (downcase buffer-file-name)))
    (ignore-errors
      (when-let* ((info (my/roam-ai--resolve-note buffer-file-name nil)))
        (my/roam-ai--reindex-file-async (plist-get info :path))))))

(add-hook 'after-save-hook #'my/roam-ai--maybe-reindex-on-save)

;; ---- Formatting & Tag Helpers ----
(defun my/roam-ai--sanitize-tags (tags)
  "Sanitize sequence of TAGS into a deduplicated list of lowercase valid Org tags."
  (let (out)
    (seq-doseq (raw (if (or (listp tags) (vectorp tags)) tags (list tags)))
      (when (stringp raw)
        (dolist (part (split-string raw "[:,\s\t]+" t))
          (let* ((clean (downcase (replace-regexp-in-string "[^a-zA-Z0-9_@]" "_" part)))
                 (trimmed (replace-regexp-in-string "\\`_+\\|_+$" "" clean)))
            (when (and (not (string-empty-p trimmed))
                       (not (member trimmed out)))
              (push trimmed out))))))
    (nreverse out)))

(defun my/roam-ai--slugify (title)
  "Convert TITLE into a filename slug matching Org-roam conventions."
  (let* ((down (downcase (string-trim title)))
         (slug (replace-regexp-in-string "[^a-z0-9]+" "_" down))
         (trimmed (replace-regexp-in-string "\\`_+\\|_+$" "" slug)))
    (if (string-empty-p trimmed) "note" trimmed)))

(defun my/roam-ai--generate-unique-id (slug roam-root)
  "Generate a unique `%Y%m%d%H%M%S` timestamp ID and file path in ROAM-ROOT."
  (let ((ts (time-convert (current-time) 'integer))
        id path)
    (while (progn
             (setq id (format-time-string "%Y%m%d%H%M%S" (seconds-to-time ts)))
             (setq path (expand-file-name (format "%s-%s.org" id slug) roam-root))
             (or (file-exists-p path)
                 (and (require 'org-roam nil t)
                      (org-roam-node-from-id id))))
      (setq ts (1+ ts)))
    (cons id path)))

(defun my/roam-ai--format-index-results (json-str header-label)
  "Parse JSON-STR from `roam-index` and format compactly with HEADER-LABEL."
  (condition-case err
      (let ((items (json-parse-string (string-trim json-str)
                                      :object-type 'alist
                                      :array-type 'list
                                      :null-object nil)))
        (if (null items)
            (format "%s: No matching notes found." header-label)
          (let (lines)
            (push (format "%s (%d results):" header-label (length items)) lines)
            (dolist (item items)
              (let* ((node-id (or (alist-get 'node_id item) ""))
                     (title (or (alist-get 'title item) "Untitled"))
                     (source (or (alist-get 'source item) "roam"))
                     (rel-path (or (alist-get 'rel_path item) ""))
                     (tags (alist-get 'tags item))
                     (people (alist-get 'people item))
                     (heading (or (alist-get 'heading item) ""))
                     (start-line (or (alist-get 'start_line item) 1))
                     (end-line (or (alist-get 'end_line item) start-line))
                     (score (or (alist-get 'score item) 0.0))
                     (snippet (or (alist-get 'snippet item) ""))
                     (cite (if (and (string= source "roam")
                                    (not (string-empty-p node-id)))
                               (format "[roam] [[id:%s][%s]]" node-id title)
                             (format "[archive] %s" title)))
                     (tags-str (if tags
                                   (format " :%s:" (string-join (mapcar #'identity tags) ":"))
                                 ""))
                     (people-str (if people
                                     (format " (People: %s)" (string-join (mapcar #'identity people) ", "))
                                   ""))
                     (sec-str (if (not (string-empty-p heading))
                                  (format " § %s" heading)
                                "")))
                (push (format "- %s%s%s | %s:L%d-%d%s (score: %.4f)\n  %s"
                              cite tags-str people-str rel-path
                              start-line end-line sec-str score snippet)
                      lines)))
            (string-join (nreverse lines) "\n"))))
    (error
     (format "Error parsing roam-index output: %s" (error-message-string err)))))

(defun my/roam-ai--apply-filetags-to-file (path clean-tags)
  "Set `#+filetags:` in file at PATH to CLEAN-TAGS, preserving any open buffer."
  (let* ((tag-line (if clean-tags
                       (format "#+filetags: :%s:" (string-join clean-tags ":"))
                     "#+filetags:"))
         (visiting (find-buffer-visiting path)))
    (if visiting
        (with-current-buffer visiting
          (save-excursion
            (save-restriction
              (widen)
              (goto-char (point-min))
              (let ((case-fold-search t))
                (if (re-search-forward "^#\\+filetags:.*$" nil t)
                    (replace-match tag-line t t)
                  (goto-char (point-min))
                  (if (re-search-forward "^#\\+title:.*$" nil t)
                      (progn
                        (end-of-line)
                        (insert "\n" tag-line))
                    (insert tag-line "\n"))))))
          (save-buffer))
      (with-temp-buffer
        (insert-file-contents path)
        (goto-char (point-min))
        (let ((case-fold-search t))
          (if (re-search-forward "^#\\+filetags:.*$" nil t)
              (replace-match tag-line t t)
            (goto-char (point-min))
            (if (re-search-forward "^#\\+title:.*$" nil t)
                (progn
                  (end-of-line)
                  (insert "\n" tag-line))
              (insert tag-line "\n"))))
        (write-region (point-min) (point-max) path nil 'silent)))))

;; ---- Tool Implementations ----
(defun my/roam-ai--tool-semantic-search (callback query &optional limit source tag)
  "Async implementation for `roam_semantic_search'."
  (if (or (not (stringp query)) (string-empty-p (string-trim query)))
      (funcall callback "Error: `query` must be a non-empty string.")
    (let* ((lim (my/roam-ai--clamp limit 8 1 15))
           (src (if (member source '("all" "roam" "archive")) source "all"))
           (args (list "search" (string-trim query)
                       "--roam-dir" (my/roam-ai--roam-root)
                       "--archive-dir" (my/roam-ai--archive-root)
                       "--limit" (number-to-string lim)
                       "--source" src
                       "--json")))
      (when (and (stringp tag) (not (string-empty-p (string-trim tag))))
        (setq args (append args (list "--tag" (string-trim tag)))))
      (my/roam-ai--run-process-async
       my/roam-ai-index-bin
       args
       (lambda (stdout)
         (funcall callback
                  (my/roam-ai--format-index-results
                   stdout (format "Hybrid search for %S" query))))
       (lambda (err)
         (funcall callback (format "Error running roam_semantic_search: %s" err)))))))

(defun my/roam-ai--tool-similar-notes (callback note-ref &optional limit source)
  "Async implementation for `roam_similar_notes'."
  (condition-case err
      (let* ((info (my/roam-ai--resolve-note note-ref nil))
             (rel (plist-get info :rel))
             (lim (my/roam-ai--clamp limit 10 1 15))
             (src (if (member source '("all" "roam" "archive")) source "all"))
             (args (list "similar" rel
                         "--roam-dir" (my/roam-ai--roam-root)
                         "--archive-dir" (my/roam-ai--archive-root)
                         "--limit" (number-to-string lim)
                         "--source" src
                         "--json")))
        (my/roam-ai--run-process-async
         my/roam-ai-index-bin
         args
         (lambda (stdout)
           (funcall callback
                    (my/roam-ai--format-index-results
                     stdout (format "Notes similar to %s" rel))))
         (lambda (proc-err)
           (funcall callback (format "Error running roam_similar_notes: %s" proc-err)))))
    (error
     (funcall callback (format "Error in roam_similar_notes: %s" (error-message-string err))))))

(defun my/roam-ai--tool-search-text (callback pattern &optional source max-matches)
  "Async implementation for `roam_search_text' via ripgrep."
  (if (or (not (stringp pattern)) (string-empty-p (string-trim pattern)))
      (funcall callback "Error: `pattern` must be a non-empty string.")
    (let* ((max-m (my/roam-ai--clamp max-matches 30 1 60))
           (src (if (member source '("all" "roam" "archive")) source "all"))
           (roam-root (my/roam-ai--roam-root))
           (archive-root (my/roam-ai--archive-root))
           (dirs (pcase src
                   ("roam" (list roam-root))
                   ("archive" (list archive-root))
                   (_ (list roam-root archive-root))))
           (existing-dirs (seq-filter #'file-directory-p dirs)))
      (if (null existing-dirs)
          (funcall callback "No note directories found.")
        (let ((args (append (list "--no-heading"
                                  "--line-number"
                                  "--color=never"
                                  "--max-count" "5"
                                  "--max-columns" "200"
                                  "--glob" "*.org"
                                  "--glob" "!pdfs/**"
                                  "--glob" "!ltximg/**"
                                  "--"
                                  pattern)
                            existing-dirs)))
          (my/roam-ai--run-process-async
           "rg"
           args
           (lambda (stdout)
             (let* ((raw-lines (split-string stdout "\n" t))
                    (capped (seq-take raw-lines max-m))
                    (rewritten
                     (mapcar
                      (lambda (line)
                        (cond
                         ((string-prefix-p roam-root line)
                          (concat "roam/" (substring line (length roam-root))))
                         ((string-prefix-p archive-root line)
                          (concat "archive/" (substring line (length archive-root))))
                         (t line)))
                      capped)))
               (if (null rewritten)
                   (funcall callback (format "No exact text matches for %S." pattern))
                 (funcall callback
                          (format "Text matches for %S (showing %d of %d):\n%s"
                                  pattern (length rewritten) (length raw-lines)
                                  (string-join rewritten "\n"))))))
           (lambda (err)
             ;; rg exits with code 1 when 0 matches are found
             (if (string-match-p "exited with 1\\b" err)
                 (funcall callback (format "No exact text matches for %S." pattern))
               (funcall callback (format "Error running rg: %s" err))))))))))

(defun my/roam-ai--tool-query-nodes (&optional title-query tag person links-for-id limit)
  "Sync implementation for `roam_query_nodes' using parameterized EmacSQL vectors."
  (require 'org-roam)
  (let* ((lim (my/roam-ai--clamp limit 25 1 50))
         (roam-root (my/roam-ai--roam-root))
         (title-q (and (stringp title-query) (not (string-empty-p (string-trim title-query)))
                       (downcase (string-trim title-query))))
         (tag-q (and (stringp tag) (not (string-empty-p (string-trim tag)))
                     (downcase (string-trim (string-trim tag) ":" ":"))))
         (person-q (and (stringp person) (not (string-empty-p (string-trim person)))
                        (downcase (string-trim person))))
         (link-id (and (stringp links-for-id) (not (string-empty-p (string-trim links-for-id)))
                       (string-trim links-for-id)))
         (all-nodes (org-roam-db-query
                     [:select [id file title properties level]
                      :from nodes
                      :order-by [(asc level) (asc title)]]))
         (all-tags (org-roam-db-query [:select [node-id tag] :from tags]))
         (tags-by-id (make-hash-table :test 'equal))
         (node-by-id (make-hash-table :test 'equal))
         out-sections)
    (dolist (trow all-tags)
      (let ((nid (nth 0 trow))
            (tg (nth 1 trow)))
        (when (and nid tg)
          (puthash nid (append (gethash nid tags-by-id) (list tg)) tags-by-id))))
    (dolist (nrow all-nodes)
      (puthash (nth 0 nrow) nrow node-by-id))

    ;; 1. If `links_for_id` is provided, query forward links and backlinks via safe EmacSQL parameters
    (when link-id
      (let* ((target-row (gethash link-id node-by-id))
             (target-title (or (nth 2 target-row) link-id))
             (fwd-rows (org-roam-db-query
                        [:select [dest] :from links
                         :where (and (= source $s1) (= type "id"))]
                        link-id))
             (back-rows (org-roam-db-query
                         [:select [source] :from links
                          :where (and (= dest $s1) (= type "id"))]
                         link-id))
             (fwd-ids (delete-dups (mapcar #'car fwd-rows)))
             (back-ids (delete-dups (mapcar #'car back-rows)))
             link-lines)
        (push (format "Links for [[id:%s][%s]]:" link-id target-title) link-lines)
        (if (null fwd-ids)
            (push "  Forward links (->): none" link-lines)
          (push "  Forward links (->):" link-lines)
          (dolist (fid fwd-ids)
            (let* ((frow (gethash fid node-by-id))
                   (ftitle (or (nth 2 frow) fid)))
              (push (format "    - [[id:%s][%s]]" fid ftitle) link-lines))))
        (if (null back-ids)
            (push "  Backlinks (<-): none" link-lines)
          (push "  Backlinks (<-):" link-lines)
          (dolist (bid back-ids)
            (let* ((brow (gethash bid node-by-id))
                   (btitle (or (nth 2 brow) bid)))
              (push (format "    - [[id:%s][%s]]" bid btitle) link-lines))))
        (push (string-join (nreverse link-lines) "\n") out-sections)))

    ;; 2. Filter nodes by title_query, tag, person (or list nodes if links_for_id was not sole query)
    (when (or title-q tag-q person-q (not link-id))
      (let (matched)
        (dolist (nrow all-nodes)
          (when (< (length matched) lim)
            (let* ((nid (nth 0 nrow))
                   (file (file-truename (or (nth 1 nrow) "")))
                   (title (or (nth 2 nrow) "Untitled"))
                   (props (nth 3 nrow))
                   (ntags (gethash nid tags-by-id))
                   (people-val (or (cdr (assoc-string "PEOPLE" props t)) ""))
                   (rel (if (string-prefix-p roam-root file)
                            (concat "roam/" (substring file (length roam-root)))
                          file)))
              (when (and (not (my/roam-ai--subpath-excluded-p rel))
                         (or (not title-q)
                             (string-match-p (regexp-quote title-q) (downcase title)))
                         (or (not tag-q)
                             (cl-some (lambda (tval) (string= (downcase tval) tag-q)) ntags))
                         (or (not person-q)
                             (string-match-p (regexp-quote person-q) (downcase people-val))))
                (let ((tags-fmt (if ntags (format " :%s:" (string-join ntags ":")) ""))
                      (people-fmt (if (not (string-empty-p (string-trim people-val)))
                                      (format " | People: %s" (string-trim people-val))
                                    "")))
                  (push (format "- [[id:%s][%s]]%s%s (%s)"
                                nid title tags-fmt people-fmt rel)
                        matched))))))
        (setq matched (nreverse matched))
        (push (if matched
                  (format "Matching Org-roam nodes (%d):\n%s"
                          (length matched) (string-join matched "\n"))
                "No matching Org-roam nodes found.")
              out-sections)))

    (string-join (nreverse out-sections) "\n\n")))

(defun my/roam-ai--tool-list-tags ()
  "Sync implementation for `roam_list_tags'."
  (require 'org-roam)
  (let ((rows (org-roam-db-query
               [:select [tag (funcall count node-id)]
                :from tags
                :group-by tag
                :order-by [(desc (funcall count node-id))]])))
    (if (null rows)
        "No tags found in Org-roam database."
      (format "Org-roam tags (%d distinct):\n%s"
              (length rows)
              (string-join
               (mapcar (lambda (r) (format "- :%s: (%d)" (nth 0 r) (nth 1 r)))
                       rows)
               "\n")))))

(defun my/roam-ai--tool-read-note (note-ref &optional start-line end-line)
  "Sync implementation for `roam_read_note'."
  (let* ((info (my/roam-ai--resolve-note note-ref nil))
         (path (plist-get info :path))
         (rel (plist-get info :rel))
         (source (plist-get info :source))
         (s-line (max 1 (if (integerp start-line) start-line 1)))
         (e-line (max s-line (if (integerp end-line) end-line (+ s-line 249)))))
    ;; Cap single read range to 400 lines to keep context compact
    (when (> (- e-line s-line) 400)
      (setq e-line (+ s-line 400)))
    (with-temp-buffer
      (insert-file-contents path)
      (let* ((all-lines (split-string (buffer-string) "\n"))
             (total (length all-lines))
             (start-idx (min (1- s-line) total))
             (end-idx (min e-line total))
             (slice (seq-subseq all-lines start-idx end-idx))
             (numbered
              (cl-loop for line in slice
                       for ln from (1+ start-idx)
                       collect (format "%4d: %s" ln line)))
             (trunc-msg (if (< end-idx total)
                            (format "\n... [truncated: showing lines %d-%d of %d total]"
                                    (1+ start-idx) end-idx total)
                          "")))
        (format "[%s] %s (lines %d-%d of %d):\n%s%s"
                source rel (1+ start-idx) end-idx total
                (string-join numbered "\n")
                trunc-msg)))))

(defun my/roam-ai--tool-set-filetags (note-ref tags)
  "Sync implementation for `roam_set_filetags'."
  (let* ((info (my/roam-ai--resolve-note note-ref nil))
         (path (plist-get info :path))
         (rel (plist-get info :rel))
         (source (plist-get info :source))
         (clean-tags (my/roam-ai--sanitize-tags tags)))
    (my/roam-ai--apply-filetags-to-file path clean-tags)
    (when (and (string= source "roam") (require 'org-roam nil t))
      (ignore-errors (org-roam-db-update-file path)))
    (my/roam-ai--reindex-file-async path)
    (format "Updated #+filetags: in %s to %s"
            rel
            (if clean-tags
                (format ":%s:" (string-join clean-tags ":"))
              "(empty)"))))

(defun my/roam-ai--tool-create-note (title body &optional tags people)
  "Sync implementation for `roam_create_note'."
  (unless (and (stringp title) (not (string-empty-p (string-trim title))))
    (error "`title` must be a non-empty string"))
  (let* ((clean-title (string-trim title))
         (clean-body (string-trim (or body "")))
         (clean-tags (my/roam-ai--sanitize-tags tags))
         (clean-people (if (and (stringp people) (not (string-empty-p (string-trim people))))
                           (string-trim people)
                         ""))
         (roam-root (my/roam-ai--roam-root))
         (slug (my/roam-ai--slugify clean-title))
         (id-and-path (my/roam-ai--generate-unique-id slug roam-root))
         (node-id (car id-and-path))
         (path (cdr id-and-path))
         (rel (concat "roam/" (file-name-nondirectory path)))
         (created-ts (format-time-string "[%Y-%m-%d %a %H:%M]"))
         (filetags-str (if clean-tags
                           (format ":%s:" (string-join clean-tags ":"))
                         ""))
         (file-content
          (concat ":PROPERTIES:\n"
                  (format ":ID:       %s\n" node-id)
                  (format ":PEOPLE:   %s\n" clean-people)
                  (format ":CREATED:  %s\n" created-ts)
                  ":END:\n"
                  (format "#+title: %s\n" clean-title)
                  (format "#+filetags: %s\n\n" filetags-str)
                  clean-body
                  "\n")))
    (make-directory roam-root t)
    (write-region file-content nil path nil 'silent)
    (when (require 'org-roam nil t)
      (ignore-errors (org-roam-db-update-file path)))
    (my/roam-ai--reindex-file-async path)
    (format "Created Org-roam note [[id:%s][%s]] at %s"
            node-id clean-title rel)))

(defun my/roam-ai--tool-append-to-note (note-ref content)
  "Sync implementation for `roam_append_to_note' (restricted to `roam/` only)."
  (unless (and (stringp content) (not (string-empty-p (string-trim content))))
    (error "`content` must be a non-empty string"))
  (let* ((info (my/roam-ai--resolve-note note-ref t))
         (path (plist-get info :path))
         (rel (plist-get info :rel))
         (trimmed-content (string-trim-right content))
         (visiting (find-buffer-visiting path)))
    (if visiting
        (with-current-buffer visiting
          (save-excursion
            (save-restriction
              (widen)
              (goto-char (point-max))
              (skip-chars-backward " \t\n")
              (insert "\n\n" trimmed-content "\n")))
          (save-buffer))
      (with-temp-buffer
        (insert-file-contents path)
        (goto-char (point-max))
        (skip-chars-backward " \t\n")
        (insert "\n\n" trimmed-content "\n")
        (write-region (point-min) (point-max) path nil 'silent)))
    (when (require 'org-roam nil t)
      (ignore-errors (org-roam-db-update-file path)))
    (my/roam-ai--reindex-file-async path)
    (format "Appended content to %s" rel)))

;; ---- gptel Tool & Preset Registrations ----
(defconst my/roam-ai-system-prompt
  "You are an Org-roam knowledge assistant with access to active Org-roam notes (`roam/`) and archived Obsidian notes (`archive/`).

Guidelines:
1. Search before reading: Prefer `roam_semantic_search` and `roam_query_nodes` to locate relevant notes and sections before calling `roam_read_note`.
2. Citations: Always cite active Org-roam notes as clickable Org links `[[id:ID][Title]]`. Never invent node IDs or note contents.
3. Archived notes: Label notes from `archive/` clearly with `[archive] Title (archive/...)` and mention that the user can press `C-c n P` while visiting an archived note to promote it into active `org-roam`.
4. Tagging taxonomy: Always call `roam_list_tags` before suggesting or applying tags so existing tag taxonomy is reused consistently.
5. Conciseness: Use valid Org-mode formatting and keep responses well-structured and direct."
  "System prompt for the `'roam` gptel preset.")

(with-eval-after-load 'gptel
  ;; 1. roam_semantic_search
  (gptel-make-tool
   :name "roam_semantic_search"
   :category "roam"
   :async t
   :description "Run local hybrid search (BM25 + dense vector embeddings via roam-index) across Org-roam and Obsidian archive notes. Returns ranked chunks with node ID, title, source, rel_path, tags, heading, line numbers, score, and snippet."
   :args (list (list :name "query"
                     :type "string"
                     :description "Natural-language or technical search query.")
               (list :name "limit"
                     :type "integer"
                     :optional t
                     :description "Maximum number of notes to return (default 8, max 15).")
               (list :name "source"
                     :type "string"
                     :enum ["all" "roam" "archive"]
                     :optional t
                     :description "Filter by note collection: 'all', 'roam', or 'archive'.")
               (list :name "tag"
                     :type "string"
                     :optional t
                     :description "Optional tag filter (e.g. 'physics' or 'paper')."))
   :function #'my/roam-ai--tool-semantic-search)

  ;; 2. roam_similar_notes
  (gptel-make-tool
   :name "roam_similar_notes"
   :category "roam"
   :async t
   :description "Find notes semantically similar to a target note using averaged chunk embeddings."
   :args (list (list :name "note_ref"
                     :type "string"
                     :description "Target note ID, canonical rel_path ('roam/...' or 'archive/...'), or path.")
               (list :name "limit"
                     :type "integer"
                     :optional t
                     :description "Maximum number of similar notes to return (default 10, max 15).")
               (list :name "source"
                     :type "string"
                     :enum ["all" "roam" "archive"]
                     :optional t
                     :description "Filter results by source: 'all', 'roam', or 'archive'."))
   :function #'my/roam-ai--tool-similar-notes)

  ;; 3. roam_search_text
  (gptel-make-tool
   :name "roam_search_text"
   :category "roam"
   :async t
   :description "Run fast exact/regex ripgrep search across .org notes in roam/ and archive/."
   :args (list (list :name "pattern"
                     :type "string"
                     :description "Regex or literal pattern for ripgrep.")
               (list :name "source"
                     :type "string"
                     :enum ["all" "roam" "archive"]
                     :optional t
                     :description "Directory scope: 'all', 'roam', or 'archive'.")
               (list :name "max_matches"
                     :type "integer"
                     :optional t
                     :description "Maximum matching lines to return (default 30, max 60)."))
   :function #'my/roam-ai--tool-search-text)

  ;; 4. roam_query_nodes
  (gptel-make-tool
   :name "roam_query_nodes"
   :category "roam"
   :description "Query the Org-roam SQLite graph for nodes by title substring, tag, :PEOPLE: property, or inspect forward links and backlinks for a node ID."
   :args (list (list :name "title_query"
                     :type "string"
                     :optional t
                     :description "Case-insensitive substring to match against node titles.")
               (list :name "tag"
                     :type "string"
                     :optional t
                     :description "Filter nodes carrying this tag.")
               (list :name "person"
                     :type "string"
                     :optional t
                     :description "Case-insensitive substring to match against :PEOPLE: property.")
               (list :name "links_for_id"
                     :type "string"
                     :optional t
                     :description "Org-roam node ID for which to list forward links and backlinks.")
               (list :name "limit"
                     :type "integer"
                     :optional t
                     :description "Maximum nodes to return (default 25, max 50)."))
   :function #'my/roam-ai--tool-query-nodes)

  ;; 5. roam_list_tags
  (gptel-make-tool
   :name "roam_list_tags"
   :category "roam"
   :description "List all existing tags in the Org-roam database ordered by usage count."
   :args nil
   :function #'my/roam-ai--tool-list-tags)

  ;; 6. roam_read_note
  (gptel-make-tool
   :name "roam_read_note"
   :category "roam"
   :description "Read lines from an Org-roam or archived note by node ID or canonical rel_path ('roam/...' or 'archive/...')."
   :args (list (list :name "note_ref"
                     :type "string"
                     :description "Node ID or canonical rel_path ('roam/...' or 'archive/...').")
               (list :name "start_line"
                     :type "integer"
                     :optional t
                     :description "1-based start line number (default 1).")
               (list :name "end_line"
                     :type "integer"
                     :optional t
                     :description "1-based inclusive end line number (default 250)."))
   :function #'my/roam-ai--tool-read-note)

  ;; 7. roam_set_filetags
  (gptel-make-tool
   :name "roam_set_filetags"
   :category "roam"
   :description "Set or replace the #+filetags: line in an Org note, update the Org-roam DB, and re-index."
   :args (list (list :name "note_ref"
                     :type "string"
                     :description "Target note ID or rel_path ('roam/...' or 'archive/...').")
               (list :name "tags"
                     :type "array"
                     :items (list :type "string")
                     :description "List of tag strings to set on the note."))
   :function #'my/roam-ai--tool-set-filetags)

  ;; 8. roam_create_note
  (gptel-make-tool
   :name "roam_create_note"
   :category "roam"
   :description "Create a new Org-roam note in ~/org/roam/ with standard :PROPERTIES: drawer (:ID:, :PEOPLE:, :CREATED:), #+title:, #+filetags:, and body."
   :args (list (list :name "title"
                     :type "string"
                     :description "Title for the new Org-roam note.")
               (list :name "body"
                     :type "string"
                     :description "Org-mode body content for the note.")
               (list :name "tags"
                     :type "array"
                     :items (list :type "string")
                     :optional t
                     :description "Optional list of tags for #+filetags:.")
               (list :name "people"
                     :type "string"
                     :optional t
                     :description "Optional value for the :PEOPLE: property."))
   :function #'my/roam-ai--tool-create-note)

  ;; 9. roam_append_to_note
  (gptel-make-tool
   :name "roam_append_to_note"
   :category "roam"
   :description "Append Org-mode content to an existing active Org-roam note in ~/org/roam/ (refuses archived notes)."
   :args (list (list :name "note_ref"
                     :type "string"
                     :description "Active Org-roam note ID or 'roam/...' rel_path.")
               (list :name "content"
                     :type "string"
                     :description "Org content to append at the end of the note."))
   :function #'my/roam-ai--tool-append-to-note)

  ;; Preset `'roam`
  (gptel-make-preset 'roam
    :description "Org-roam knowledge assistant (search, query, categorize, link)"
    :backend my/roam-ai-agent-backend
    :model my/roam-ai-agent-model
    :tools '("roam_semantic_search"
             "roam_similar_notes"
             "roam_search_text"
             "roam_query_nodes"
             "roam_list_tags"
             "roam_read_note"
             "roam_set_filetags"
             "roam_create_note"
             "roam_append_to_note")
    :system my/roam-ai-system-prompt))

;; ---- Interactive Commands ----

;;;###autoload
(defun my/roam-ai-agent ()
  "Open or switch to `*Roam-AI*` with the `'roam` preset applied buffer-locally."
  (interactive)
  (require 'gptel)
  (let ((buf (get-buffer-create "*Roam-AI*")))
    (with-current-buffer buf
      (unless (derived-mode-p 'org-mode)
        (org-mode))
      (unless (bound-and-true-p gptel-mode)
        (gptel-mode 1))
      (gptel--apply-preset
       'roam
       (lambda (var val)
         (set (make-local-variable var) val)))
      (setq-local gptel-use-tools t)
      (when (= (buffer-size) 0)
        (insert "#+title: Roam AI Knowledge Assistant\n\n* Prompt\n")))
    (pop-to-buffer buf)
    (goto-char (point-max))))

;;;###autoload
(defun my/roam-semantic-find (query)
  "Hybrid semantic + BM25 search across Org-roam and archive notes for QUERY."
  (interactive "sRoam semantic search: ")
  (when (string-empty-p (string-trim query))
    (user-error "Search query cannot be empty"))
  (message "Searching notes for %S..." query)
  (my/roam-ai--run-process-async
   my/roam-ai-index-bin
   (list "search" (string-trim query)
         "--roam-dir" (my/roam-ai--roam-root)
         "--archive-dir" (my/roam-ai--archive-root)
         "--limit" "15"
         "--json")
   (lambda (stdout)
     (let ((items (condition-case nil
                      (json-parse-string (string-trim stdout)
                                         :object-type 'alist
                                         :array-type 'list
                                         :null-object nil)
                    (error nil))))
       (if (null items)
           (message "No matching notes found for %S." query)
         (let (candidates)
           (dolist (item items)
             (let* ((title (or (alist-get 'title item) "Untitled"))
                    (source (or (alist-get 'source item) "roam"))
                    (rel-path (or (alist-get 'rel_path item) ""))
                    (tags (alist-get 'tags item))
                    (heading (or (alist-get 'heading item) ""))
                    (start-line (or (alist-get 'start_line item) 1))
                    (score (or (alist-get 'score item) 0.0))
                    (snippet (or (alist-get 'snippet item) ""))
                    (tags-str (if tags
                                  (format " :%s:" (string-join (mapcar #'identity tags) ":"))
                                ""))
                    (sec-str (if (not (string-empty-p heading))
                                 (format " > %s" heading)
                               ""))
                    (cand-str (format "[%-7s %.3f] %s%s%s — %s"
                                      source score title tags-str sec-str
                                      (truncate-string-to-width snippet 90 nil nil "…"))))
               (push (cons cand-str (cons rel-path start-line)) candidates)))
           (setq candidates (nreverse candidates))
           (let* ((choice
                   (completing-read
                    (format "Roam results (%s): " query)
                    (lambda (str pred action)
                      (if (eq action 'metadata)
                          '(metadata (display-sort-function . identity)
                                     (cycle-sort-function . identity))
                        (complete-with-action action candidates str pred)))
                    nil t))
                  (target (cdr (assoc choice candidates))))
             (when target
               (let* ((info (my/roam-ai--resolve-note (car target) nil))
                      (path (plist-get info :path))
                      (line (cdr target)))
                 (find-file path)
                 (goto-char (point-min))
                 (forward-line (max 0 (1- line)))
                 (recenter))))))))
   (lambda (err)
     (message "Roam semantic search failed: %s" err))))

(defun my/roam-ai--extract-json-object (text)
  "Extract and parse a JSON object from LLM response TEXT, stripping code fences."
  (let ((cleaned (string-trim text)))
    (when (string-match "```\\(?:json\\)?[ \t\n]*\\(\\(?:.\\|\n\\)*?\\)```" cleaned)
      (setq cleaned (string-trim (match-string 1 cleaned))))
    (when (and (not (string-prefix-p "{" cleaned))
               (string-match "\\({\\(?:.\\|\n\\)*}\\)" cleaned))
      (setq cleaned (match-string 1 cleaned)))
    (json-parse-string cleaned
                       :object-type 'alist
                       :array-type 'list
                       :null-object nil)))

;;;###autoload
(defun my/roam-ai-categorize ()
  "Suggest and interactively apply `#+filetags:` for the current Org note."
  (interactive)
  (unless buffer-file-name
    (user-error "Current buffer is not visiting a file"))
  (let* ((info (my/roam-ai--resolve-note buffer-file-name nil))
         (path (plist-get info :path))
         (rel (plist-get info :rel))
         (note-text (buffer-substring-no-properties
                     (point-min)
                     (min (point-max) (+ (point-min) 12000))))
         (existing-tags
          (when (require 'org-roam nil t)
            (mapcar #'car
                    (org-roam-db-query
                     [:select [tag (funcall count node-id)]
                      :from tags
                      :group-by tag
                      :order-by [(desc (funcall count node-id))]]))))
         (prompt
          (format "Analyze the following Org note (%s) and suggest appropriate tags.\n\nExisting Org-roam tag taxonomy (prefer reusing these):\n%s\n\nReturn ONLY a valid JSON object with this exact schema:\n{\"tags\": [\"existing_or_chosen_tag1\", \"tag2\"], \"new_tags\": [\"any_newly_coined_tag\"], \"reason\": \"1-sentence explanation\"}\n\n--- BEGIN NOTE ---\n%s\n--- END NOTE ---"
                  rel
                  (if existing-tags (string-join existing-tags ", ") "(none)")
                  note-text)))
    (require 'gptel)
    (message "Categorizing %s via %s..." rel my/roam-ai-fast-model)
    (let ((gptel-backend (gptel-get-backend my/roam-ai-fast-backend))
          (gptel-model my/roam-ai-fast-model)
          (gptel-use-tools nil)
          (gptel-tools nil))
      (gptel-request
       prompt
       :system "You are a precise Org-roam taxonomy assistant. Respond ONLY with a valid JSON object."
       :callback
       (lambda (response req-info)
         (if (not (stringp response))
             (message "Categorize request failed: %s" (plist-get req-info :status))
           (condition-case err
               (let* ((parsed (my/roam-ai--extract-json-object response))
                      (tags (my/roam-ai--sanitize-tags (alist-get 'tags parsed)))
                      (new-tags (my/roam-ai--sanitize-tags (alist-get 'new_tags parsed)))
                      (all-suggested (delete-dups (append tags new-tags)))
                      (reason (or (alist-get 'reason parsed) "No reason provided."))
                      (initial-input (string-join all-suggested " "))
                      (edited
                       (read-string
                        (format "Tags for %s (%s) [RET to apply, C-g to cancel]: "
                                (file-name-nondirectory path) reason)
                        initial-input)))
                 (let ((final-tags (my/roam-ai--sanitize-tags (split-string edited "[:,\s\t]+" t))))
                   (my/roam-ai--tool-set-filetags path final-tags)
                   (message "Applied tags :%s: to %s"
                            (string-join final-tags ":") rel)))
             (error
              (message "Failed to parse categorize response: %s" (error-message-string err))))))))))

;;;###autoload
(defun my/roam-ai-suggest-links ()
  "Suggest backlinks, connections, and spin-out concepts for the current Org note."
  (interactive)
  (unless buffer-file-name
    (user-error "Current buffer is not visiting a file"))
  (let* ((info (my/roam-ai--resolve-note buffer-file-name nil))
         (rel (plist-get info :rel))
         (note-excerpt (buffer-substring-no-properties
                        (point-min)
                        (min (point-max) (+ (point-min) 8000)))))
    (message "Finding semantically similar notes for %s..." rel)
    (my/roam-ai--run-process-async
     my/roam-ai-index-bin
     (list "similar" rel
           "--roam-dir" (my/roam-ai--roam-root)
           "--archive-dir" (my/roam-ai--archive-root)
           "--limit" "12"
           "--json")
     (lambda (stdout)
       (let* ((formatted-candidates
               (my/roam-ai--format-index-results stdout "Candidate similar notes"))
              (prompt
               (format "Analyze the current Org note (%s) alongside its top semantically similar notes.\n\nProduce a concise Org-mode report with:\n1. *Recommended Links*: Which active `[roam]` candidates should be linked, using clickable `[[id:ID][Title]]` links and a 1-sentence explanation of how they connect.\n2. *Archive Candidates to Promote*: Any `[archive]` notes worth promoting into active Org-roam (remind the user they can open the note and press `C-c n P`).\n3. *Candidate Spin-out Concepts*: 2-3 atomic note ideas that could be spun out from the current note.\n\n--- CURRENT NOTE (%s) ---\n%s\n\n--- SIMILAR CANDIDATES ---\n%s"
                       rel rel note-excerpt formatted-candidates)))
         (require 'gptel)
         (message "Synthesizing link suggestions via %s..." my/roam-ai-fast-model)
         (let ((gptel-backend (gptel-get-backend my/roam-ai-fast-backend))
               (gptel-model my/roam-ai-fast-model)
               (gptel-use-tools nil)
               (gptel-tools nil))
           (gptel-request
            prompt
            :system "You are an Org-roam knowledge graph curator. Output clean Org-mode text with clickable [[id:ID][Title]] links for active roam notes. Never invent node IDs."
            :callback
            (lambda (response req-info)
              (if (not (stringp response))
                  (message "Link suggestion request failed: %s" (plist-get req-info :status))
                (let ((buf (get-buffer-create "*Roam-Suggestions*")))
                  (with-current-buffer buf
                    (let ((inhibit-read-only t))
                      (erase-buffer)
                      (org-mode)
                      (insert (format "#+title: Link Suggestions for %s\n\n%s\n"
                                      rel (string-trim response)))
                      (goto-char (point-min))))
                  (display-buffer buf)
                  (message "Link suggestions ready in *Roam-Suggestions*."))))))))
     (lambda (err)
       (message "Similar notes lookup failed: %s" err)))))

;; ---- Global Keybindings ----
(global-set-key (kbd "C-c n a") #'my/roam-ai-agent)
(global-set-key (kbd "C-c n q") #'my/roam-semantic-find)
(global-set-key (kbd "C-c n t") #'my/roam-ai-categorize)
(global-set-key (kbd "C-c n r") #'my/roam-ai-suggest-links)

(provide 'roam-ai)
