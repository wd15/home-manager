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
             (raw (shell-command-to-string
                   (format "%s auth application-default print-access-token 2>/dev/null"
                           (shell-quote-argument gcloud))))
             (token (string-trim raw)))
        (when (string-empty-p token)
          (user-error "No gcloud ADC token; run `gcloud auth application-default login'"))
        (setq my/ai--gcloud-token-cache (cons (+ now 2700) token))
        token))))

(defun my/ai--vertex-headers ()
  "Return Bearer and quota-project headers for Vertex AI requests."
  `(("Authorization" . ,(concat "Bearer " (my/ai--gcloud-access-token)))
    ("x-goog-user-project" . ,my/ai-vertex-project-id)))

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

(use-package gptel-agent
  :bind (("C-c g a" . gptel-agent))
  :config
  (gptel-agent-update))
