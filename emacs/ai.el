;; ---- AI Integration (gptel + gptel-agent) ----
(require 'subr-x)

(defvar my/ai-secret-dir
  (expand-file-name "agenix/"
                    (or (getenv "XDG_RUNTIME_DIR")
                        (format "/run/user/%d" (user-uid))))
  "Directory where Home Manager agenix decrypts API key files.")

(defun my/ai--read-secret-file (path &optional auth-host)
  "Read API key from PATH, falling back to auth-source for AUTH-HOST."
  (cond
   ((file-readable-p path)
    (with-temp-buffer
      (insert-file-contents path)
      (string-trim (buffer-string))))
   (auth-host
    (gptel-api-key-from-auth-source auth-host))
   (t
    (user-error "API key file not found: %s" path))))

(defun my/ai-read-secret (filename &optional auth-host)
  "Return a zero-arg key loader for FILENAME in `my/ai-secret-dir'."
  (apply-partially #'my/ai--read-secret-file
                   (expand-file-name filename my/ai-secret-dir)
                   auth-host))

;; ---- GCP Vertex AI (Work Billing via gcloud ADC) ----
(defvar my/ai-vertex-project-id "nist-gcp-mml-am-digital-twin"
  "GCP project ID billed for Vertex AI requests.")

(defvar my/ai--gcloud-token-cache nil
  "Cached cons cell (EXPIRES-AT . TOKEN) for gcloud ADC.")

(defun my/ai--gcloud-access-token ()
  "Return a cached gcloud ADC access token, refreshing every 45 minutes."
  (let ((now (float-time)))
    (if (and my/ai--gcloud-token-cache
             (< now (car my/ai--gcloud-token-cache)))
        (cdr my/ai--gcloud-token-cache)
      (let* ((gcloud (or (executable-find "gcloud")
                         (user-error "Cannot find `gcloud' on Emacs exec-path")))
             (timeout-bin (executable-find "timeout"))
             (cmd (if timeout-bin
                      (format "%s 15s %s auth application-default print-access-token 2>/dev/null"
                              (shell-quote-argument timeout-bin)
                              (shell-quote-argument gcloud))
                    (format "%s auth application-default print-access-token 2>/dev/null"
                            (shell-quote-argument gcloud))))
             (raw (shell-command-to-string cmd))
             (token (string-trim raw)))
        (when (string-empty-p token)
          (user-error "No gcloud ADC token (or timed out); run `gcloud auth application-default login'"))
        (setq my/ai--gcloud-token-cache (cons (+ now 2700) token))
        token))))

(defun my/ai--vertex-headers ()
  "Return Bearer and quota-project headers for Vertex AI requests."
  `(("Authorization" . ,(concat "Bearer " (my/ai--gcloud-access-token)))
    ("x-goog-user-project" . ,my/ai-vertex-project-id)))

;; ---- NIST RChat (Internal Anthropic-Compatible Proxy) ----
(defun my/ai--rchat-headers (&rest _)
  "Return Bearer, x-api-key, and version headers for NIST RChat."
  (let ((key (funcall (my/ai-read-secret "rchat-api-key"))))
    `(("Authorization" . ,(concat "Bearer " key))
      ("x-api-key" . ,key)
      ("anthropic-version" . "2023-06-01"))))

(use-package gptel
  :ensure t
  :bind (("C-c g c" . gptel)
         ("C-c g s" . gptel-send)
         ("C-c g m" . gptel-menu)
         ("C-c g r" . gptel-rewrite)
         ("C-c g k" . gptel-abort))

  :config
  (setq gptel-default-mode 'org-mode
        gptel-confirm-tool-calls 'auto
        gptel-include-tool-results 'call)

  ;; Strip gptel's response property when yanking text into a new prompt
  (when (listp yank-excluded-properties)
    (add-to-list 'yank-excluded-properties 'gptel))

  ;; Personal Google AI Studio (agenix key)
  (setq my/gptel-gemini-personal
        (gptel-make-gemini "Gemini-Personal"
          :key (my/ai-read-secret "gemini-personal-api-key" "gemini.google.com")
          :stream t
          :models '(gemini-3.5-flash-lite
                    gemini-3.6-flash
                    gemini-3.8-flash
                    gemini-4-hydrogen
                    gemini-2.5-flash
                    gemini-2.5-flash-lite)))

  ;; Work GCP Vertex AI (global OpenAI-compatible endpoint via gcloud ADC)
  (gptel-make-openai "Vertex-Work"
    :host "aiplatform.googleapis.com"
    :endpoint (format "/v1/projects/%s/locations/global/endpoints/openapi/chat/completions"
                      my/ai-vertex-project-id)
    :stream t
    :key #'my/ai--gcloud-access-token
    :header #'my/ai--vertex-headers
    :models '(google/gemini-3.5-flash-lite
              google/gemini-3.8-flash
              google/gemini-4-hydrogen
              google/gemini-4-argon
              google/gemini-4-carbon))

  ;; Default to the fast personal tier; flip to Vertex-Work via C-c g m -> -m
  (setq gptel-backend my/gptel-gemini-personal
        gptel-model 'gemini-3.5-flash-lite))

  ;; NIST RChat (requires NIST network/VPN; no moderate data)
  (gptel-make-anthropic "RChat-NIST"
    :host "rchat.nist.gov"
    :endpoint "/proxy/v1/messages"
    :stream t
    :key (my/ai-read-secret "rchat-api-key")
    :header #'my/ai--rchat-headers
    :models '((Beam-1.0-501B-A23B-NVFP4
               :description "NIST RChat large model (501B)"
               :capabilities (tool-use))
              (Muse-Glimmer-30B
               :description "NIST RChat smaller, faster model (30B)"
               :capabilities (tool-use))))

(defun my/gptel-agent-pin-driver (&rest _)
  "Pin the `gptel-agent' and `gptel-plan' presets to Vertex-Work Argon."
  (dolist (name '(gptel-agent gptel-plan))
    (when-let* ((spec (alist-get name gptel--known-presets)))
      (let ((updated (copy-sequence spec)))
        (setq updated (plist-put updated :backend "Vertex-Work"))
        (setq updated (plist-put updated :model 'google/gemini-4-argon))
        (setf (alist-get name gptel--known-presets) updated)))))

(use-package gptel-agent
  :bind (("C-c g a" . gptel-agent))
  :config
  (add-to-list 'gptel-agent-dirs
               (expand-file-name "~/git/home-manager/emacs/agents")
               t)
  (advice-add 'gptel-agent-update :after #'my/gptel-agent-pin-driver)
  (gptel-agent-update))


;; ---- NIST RChat Prometheus Load Check ----
(require 'url)
(require 'url-util)

(defvar my/rchat-prometheus-url
  "http://pn115004-c.nist.gov:50400/api/v1/query"
  "Prometheus instant-query endpoint for NIST RChat vLLM metrics.")

(defvar my/rchat-models
  '("Beam-1.0-501B-A23B-NVFP4" "Muse-Glimmer-30B")
  "NIST RChat model names to report in `my/rchat-load'.")

(defun my/rchat--parse-prom-vector ()
  "Parse Prometheus instant-query JSON in current buffer into a (model . value) alist."
  (unless (bound-and-true-p url-http-end-of-headers)
    (error "Incomplete HTTP response from Prometheus"))
  (when (and (bound-and-true-p url-http-response-status)
             (not (<= 200 url-http-response-status 299)))
    (error "HTTP %s from Prometheus" url-http-response-status))
  (goto-char url-http-end-of-headers)
  (let* ((json (json-parse-buffer :object-type 'alist :array-type 'list))
         (status (alist-get 'status json))
         (results (alist-get 'result (alist-get 'data json))))
    (unless (equal status "success")
      (error "Prometheus error: %s" (or (alist-get 'error json) status)))
    (mapcar (lambda (entry)
              (cons (alist-get 'model_name (alist-get 'metric entry))
                    (cadr (alist-get 'value entry))))
            results)))

(defun my/rchat--load-callback (status slot state)
  "Handle an async Prometheus HTTP response for SLOT in STATE."
  (unwind-protect
      (if-let* ((err (plist-get status :error)))
          (aset state 3 (format "%S" err))
        (condition-case parse-err
            (aset state slot (my/rchat--parse-prom-vector))
          (error
           (aset state 3 (error-message-string parse-err)))))
    (kill-buffer (current-buffer)))
  (aset state 0 (1- (aref state 0)))
  (when (= (aref state 0) 0)
    (if-let* ((err (aref state 3)))
        (message "RChat Prometheus error (check NIST network/VPN): %s" err)
      (let* ((running (aref state 1))
             (waiting (aref state 2))
             (summary
              (mapconcat
               (lambda (model)
                 (format "%s: %s running, %s waiting"
                         model
                         (or (cdr (assoc model running)) "n/a")
                         (or (cdr (assoc model waiting)) "n/a")))
               my/rchat-models
               "  |  ")))
        (message "RChat load — %s" summary)))))

(defun my/rchat-load ()
  "Asynchronously display current running and waiting NIST RChat requests."
  (interactive)
  (let ((state (vector 2 nil nil nil)) ; [remaining running waiting error]
        (queries
         '((1 . "sum by (model_name) (vllm:num_requests_running)")
           (2 . "sum by (model_name) (vllm:num_requests_waiting)"))))
    (message "Querying NIST RChat Prometheus...")
    (dolist (q queries)
      (let ((url (concat my/rchat-prometheus-url "?"
                         (url-build-query-string `(("query" ,(cdr q)))))))
        (url-retrieve url #'my/rchat--load-callback (list (car q) state) t t)))))

;; Fits alongside your existing C-c g {c,s,m,r,a,k} bindings without waiting for gptel to load
(global-set-key (kbd "C-c g l") #'my/rchat-load)

;; ---- Tool-Call Permissions (gptel-permit) ----
(use-package gptel-permit
  :defer t
  :init
  (with-eval-after-load 'gptel
    (require 'gptel-permit))
  :config
  (setq gptel-permit-protected-dirs
        (list (expand-file-name "~/.ssh/")
              (expand-file-name "~/.gnupg/")
              (expand-file-name "~/.config/gcloud/")
              my/ai-secret-dir
              (expand-file-name "~/org/"))
        gptel-permit-global-rules
        '(;; 1. Hard-deny sensitive directories (regexp catches Nix symlinks too)
          (:conditions ((path . "\\(\\.ssh\\|\\.gnupg\\|\\.config/gcloud\\|/agenix/\\|/org/\\|/org$\\)"))
           :action deny)
          (:conditions ((path . :inside-protected-dirs))
           :action deny)
          (:tool "Bash"
           :conditions ((:command . "\\(\\.ssh\\|\\.gnupg\\|\\.config/gcloud\\|agenix\\|~/org\\b\\|/org/\\)"))
           :action deny)

          ;; 1b. Hard-deny recursive searches over massive system trees or bare ~/
          (:tool "Glob"
           :conditions ((path . "^/$\\|^/\\(nix\\|usr\\|proc\\|sys\\|dev\\|var\\|lib64?\\|boot\\|run\\)\\(/\\|$\\)\\|^/home\\(/[^/]+\\)?/?$\\|^~/?$"))
           :action deny)
          (:tool "Grep"
           :conditions ((path . "^/$\\|^/\\(nix\\|usr\\|proc\\|sys\\|dev\\|var\\|lib64?\\|boot\\|run\\)\\(/\\|$\\)\\|^/home\\(/[^/]+\\)?/?$\\|^~/?$"))
           :action deny)
          (:tool "Bash"
           :conditions ((:command . "\\b\\(tree\\|find\\|rg\\|fd\\)\\b.*[[:space:]]/\\(nix\\|usr\\|proc\\|sys\\|dev\\)\\(/\\|[[:space:]]\\|$\\)\\|\\b\\(tree\\|find\\|rg\\|fd\\)\\b.*[[:space:]]/\\([[:space:]]\\|$\\)"))
           :action deny)

          ;; 2. Auto-allow orchestration tools (sub-agent calls are still checked)
          (:tool "Agent"     :action allow)
          (:tool "TodoWrite" :action allow)
          (:tool "Skill"     :action allow)

          ;; 2b. Org-roam dedicated tools (read-only allowed; mutations prompt)
          (:tool-group roam-read  :action allow)
          (:tool-group roam-write :action ask)

          ;; 3. Auto-allow reads and edits strictly inside the active project root
          (:tool-group read   :conditions ((path . :inside-project)) :action allow)
          (:tool-group write  :conditions ((path . :inside-project)) :action allow)
          (:tool-group search :action allow)

          ;; 4. Auto-allow local test/build runners and read-only VCS inspection
          (:tool "Bash"
           :conditions ((:command . "^\\(pytest\\|julia\\|make\\|latexmk\\|jj\\( -R [^[:space:]]+\\)? \\(status\\|diff\\|log\\)\\|git\\( -C [^[:space:]]+\\)? \\(status\\|diff\\|log\\)\\)\\b[^;&|`$<>]*$"))
           :action allow)

          ;; 5. Prompt on everything else (outside-project paths, other Bash commands)
          (:action ask)))
  (dolist (tool '("roam_semantic_search" "roam_similar_notes" "roam_search_text"
                  "roam_query_nodes" "roam_list_tags" "roam_read_note"))
    (unless (assoc tool gptel-permit-tool-groups)
      (push (list tool :tool-group 'roam-read) gptel-permit-tool-groups)))
  (dolist (tool '("roam_set_filetags" "roam_create_note" "roam_append_to_note"))
    (unless (assoc tool gptel-permit-tool-groups)
      (push (list tool :tool-group 'roam-write) gptel-permit-tool-groups)))
  (gptel-permit-mode 1))
