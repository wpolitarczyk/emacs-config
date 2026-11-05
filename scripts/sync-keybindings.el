;;; scripts/sync-keybindings.el --- Synchronize keybindings.org with config.org -*- lexical-binding: t -*-

;;; Commentary:
;;
;; This script automatically synchronizes `keybindings.org` with the keybinding
;; declarations defined in `config.org` (and tangled to `config.el`).
;;
;; Key features:
;; 1. Extracts keybindings from:
;;    - `use-package` :bind (both global and scoped :map declarations)
;;    - `use-package` :bind-keymap
;;    - `global-set-key` and `keymap-global-set`
;;    - `define-key`
;;    - `defhydra` transient menus and their global entry points
;;
;; 2. Supports comment hints in `config.org`:
;;    Place a comment on the same line or immediately preceding the binding:
;;    - Short format:
;;        ;; @key <Category> | <Description>
;;        ;; @key <Category> | <Scope> | <Description>
;;    - Tagged format:
;;        ;; @category: <Category>
;;        ;; @desc: <Description>
;;        ;; @scope: <Scope>
;;    - Ignore/skip:
;;        ;; @ignore  (or ;; @skip)
;;
;; 3. Intelligent fallbacks:
;;    If no comment hint is present, category is inferred from config.org's
;;    enclosing section heading, scope from the keymap, and description is
;;    preserved from existing keybindings.org or the command's docstring.
;;
;; Usage:
;;   CLI (via Makefile):
;;     make sync-keys          # Sync and update keybindings.org
;;     make check-keys         # Check status (dry-run without modifying)
;;
;;   Emacs interactive:
;;     M-x my/sync-keybindings
;;

(require 'org)
(require 'org-element)
(require 'subr-x)
(require 'cl-lib)

(defgroup my/sync-keybindings nil
  "Keybindings reference synchronizer."
  :group 'convenience)

(defcustom my/sync-keybindings-config-file "config.org"
  "Path to the configuration file (defaults to config.org)."
  :type 'file
  :group 'my/sync-keybindings)

(defcustom my/sync-keybindings-ref-file "keybindings.org"
  "Path to the keybindings reference file (defaults to keybindings.org)."
  :type 'file
  :group 'my/sync-keybindings)

(defconst my/sync-keys--default-heading-map
  '(("Quick Discovery Tools (When You Forget a Key)" . "Quick Discovery Tools (When You Forget a Key)")
    ("Navigation & Editing Enhancements"            . "Navigation & Cursor Movement")
    ("Fast Cursor Navigation with avy (M-j)"        . "Navigation & Cursor Movement")
    ("Moving Lines & Selected Regions with drag-stuff" . "Navigation & Cursor Movement")
    ("Minibuffer, Search & Completion Ecosystem"     . "Minibuffer, Search & Outline")
    ("Live Minibuffer Search with Consult"          . "Minibuffer, Search & Outline")
    ("Contextual Actions with Embark"               . "Minibuffer, Search & Outline")
    ("Window Management & Desktop Layout"           . "Windows, Workspaces & Tabs")
    ("Global Text Scaling"                          . "Windows, Workspaces & Tabs")
    ("Native Tab Bar & Window Configuration History" . "Windows, Workspaces & Tabs")
    ("Visual Undo Tree with vundo"                  . "Editing & Undo Management")
    ("Native Linear Undo & Redo"                    . "Editing & Undo Management")
    ("Editing Utilities with crux"                  . "Editing & Undo Management")
    ("Git Integration"                              . "Git & Version Control")
    ("Org Mode: The Operational Core"               . "Org Mode & GTD Task Management")
    ("LaTeX & Academic Research"                    . "LaTeX & Academic Research")
    ("Development & Language Ecosystems"            . "Coding & AI Intelligence")
    ("Programming"                                  . "Coding & AI Intelligence")
    ("AI Code Assistant with Gemini CLI"            . "Coding & AI Intelligence")
    ("Snippets & Code Templates"                    . "Snippets & Bilingual Spellcheck")
    ("Syntax Checking with Flycheck"                . "Snippets & Bilingual Spellcheck")
    ("Spell Checking with Flyspell"                 . "Snippets & Bilingual Spellcheck")
    ("Document Viewer (pdf-tools)"                  . "PDF Document Viewer")
    ("Hydra"                                        . "Master Hydra Index")
    ("Global Keybindings & Platform Tweaks"         . "Windows, Workspaces & Tabs")
    ("Auxiliary Tools & Productivity Enhancements"  . "Navigation & Cursor Movement")
    ("Interactive Configuration Shortcuts"          . "Quick Discovery Tools (When You Forget a Key)"))
  "Default mapping from config.org section headings to reference guide categories.")

;;; Utility Functions

(defun my/sync-keys--clean-symbol (sym-or-str)
  "Convert SYM-OR-STR into a clean symbol name without markup or quote prefixes."
  (let ((s (if (symbolp sym-or-str) (symbol-name sym-or-str) (format "%s" sym-or-str))))
    (setq s (replace-regexp-in-string "^[~#'`]+" "" s))
    (setq s (replace-regexp-in-string "[~']+$" "" s))
    (string-trim s)))

(defun my/sync-keys--clean-key (key-str)
  "Convert KEY-STR into clean key string without tildes."
  (let ((s (if (stringp key-str) key-str (format "%s" key-str))))
    (setq s (replace-regexp-in-string "^~" "" s))
    (setq s (replace-regexp-in-string "~$" "" s))
    (string-trim s)))

(defun my/sync-keys--format-key (key)
  "Format KEY for Org table cell, wrapping in ~ unless already marked up."
  (if (or (string-prefix-p "~" key) (string-prefix-p "*" key) (string-match-p "<kbd>" key))
      key
    (format "~%s~" key)))

(defun my/sync-keys--format-cmd (cmd)
  "Format CMD for Org table cell, wrapping in ~ unless already marked up."
  (let ((s (if (symbolp cmd) (symbol-name cmd) (format "%s" cmd))))
    (if (or (string-prefix-p "~" s) (string-prefix-p "*" s))
        s
      (format "~%s~" s))))

(defun my/sync-keys--clean-scope (map-sym)
  "Convert MAP-SYM into a user-friendly scope string like LaTeX Mode."
  (let ((s (if (symbolp map-sym) (symbol-name map-sym) (format "%s" map-sym))))
    (cond
     ((string-match "^\\([a-zA-Z0-9-]+\\)-mode-map$" s)
      (let ((mode (match-string 1 s)))
        (cond
         ((string= mode "LaTeX") "LaTeX Mode")
         (t (concat (capitalize mode) " Mode")))))
     ((string= s "company-active-map") "Prog Mode")
     ((string= s "pdf-view-mode-map") "PDF View")
     ((string= s "flyspell-mode-map") "Flyspell")
     ((string= s "flycheck-command-map") "Flycheck")
     ((string= s "grep-mode-map") "Grep Mode")
     ((string= s "dired-mode-map") "Dired Mode")
     (t s))))

(defun my/sync-keys--parse-hint (comment-str)
  "Parse COMMENT-STR for @key, @category, @desc, @scope, @ignore tags."
  (when comment-str
    (cond
     ((string-match-p "@\\(ignore\\|skip\\)" comment-str)
      '(:ignore t))
     ;; Short format: @key Category | Description
     ;; or: @key Category | Scope | Description
     ((string-match "@key[ \t:]*\\([^;\n]+\\)" comment-str)
      (let* ((raw (string-trim (match-string 1 comment-str)))
             (parts (split-string raw "[ \t]*|[ \t]*" t)))
        (cond
         ((= (length parts) 1)
          (list :category (nth 0 parts)))
         ((= (length parts) 2)
          (list :category (nth 0 parts) :desc (nth 1 parts)))
         ((>= (length parts) 3)
          (list :category (nth 0 parts) :scope (nth 1 parts) :desc (nth 2 parts))))))
     ;; Tagged format
     ((or (string-match "@category:[ \t]*\\([^;\n]+\\)" comment-str)
          (string-match "@desc:[ \t]*\\([^;\n]+\\)" comment-str)
          (string-match "@scope:[ \t]*\\([^;\n]+\\)" comment-str))
      (let ((cat (and (string-match "@category:[ \t]*\\([^;\n|]+\\)" comment-str)
                      (string-trim (match-string 1 comment-str))))
            (desc (and (string-match "@desc:[ \t]*\\([^;\n|]+\\)" comment-str)
                       (string-trim (match-string 1 comment-str))))
            (scope (and (string-match "@scope:[ \t]*\\([^;\n|]+\\)" comment-str)
                        (string-trim (match-string 1 comment-str)))))
        (list :category cat :desc desc :scope scope))))))

(defun my/sync-keys--extract-comments-by-line (text)
  "Return an alist of (LINE-NUM . HINT) for all comment hints found in TEXT."
  (let ((hints '())
        (line-num 1))
    (with-temp-buffer
      (insert text)
      (goto-char (point-min))
      (while (not (eobp))
        (let* ((line (buffer-substring-no-properties (line-beginning-position) (line-end-position)))
               (match (string-match "\\(;+.*\\)$" line))
               (comment-str (and match (match-string 1 line)))
               (code-part (string-trim (if match (substring line 0 match) line))))
          (when comment-str
            (let ((hint (my/sync-keys--parse-hint comment-str)))
              (when hint
                (push (cons line-num (append hint (list :comment-only (string-empty-p code-part)))) hints)))))
        (setq line-num (1+ line-num))
        (forward-line 1)))
    (nreverse hints)))

(defun my/sync-keys--find-hint-for-line (line-num hints-alist)
  "Find hint for LINE-NUM: either on same line, or comment-only on line-num - 1."
  (or (cdr (assq line-num hints-alist))
      (let ((prev (assq (1- line-num) hints-alist)))
        (and prev (plist-get (cdr prev) :comment-only) (cdr prev)))))

;;; Extraction from config.org

(defun my/sync-keys--normalize-key (key)
  "Convert key expression into standard string representation."
  (cond
   ((stringp key) key)
   ((and (listp key) (eq (car key) 'kbd) (stringp (cadr key)))
    (cadr key))
   ((vectorp key)
    (format "<%s>" (mapconcat #'symbol-name key " ")))
   (t (format "%s" key))))

(defun my/sync-keys--normalize-cmd (cmd)
  "Normalize command expression."
  (cond
   ((and (listp cmd) (memq (car cmd) '(quote function)) (symbolp (cadr cmd)))
    (cadr cmd))
   ((symbolp cmd) cmd)
   ((and (listp cmd) (eq (car cmd) 'lambda)) 'lambda)
   (t cmd)))

(defun my/sync-keys--is-tangled (src-block-element)
  "Return non-nil if SRC-BLOCK-ELEMENT is tangled."
  (let* ((params (org-element-property :parameters src-block-element))
         (block-tangle (and params (string-match ":tangle[ \t]+\\([^ \t\n]+\\)" params)
                            (match-string 1 params))))
    (if (and block-tangle (string= (downcase block-tangle) "no"))
        nil
      ;; Check ancestor headlines
      (let ((curr (org-element-property :parent src-block-element))
            (tangled t))
        (while (and curr tangled)
          (when (eq (org-element-type curr) 'headline)
            (let ((ha (or (org-element-property :HEADER-ARGS curr)
                          (org-element-property :header-args curr))))
              (when (and ha (string-match ":tangle[ \t]+\\([^ \t\n]+\\)" ha))
                (when (string= (downcase (match-string 1 ha)) "no")
                  (setq tangled nil)))))
          (setq curr (org-element-property :parent curr)))
        tangled))))

(defun my/sync-keys--extract-bindings-from-src (code-str top-heading sub-heading)
  "Extract all declared keybindings from CODE-STR."
  (let* ((hints (my/sync-keys--extract-comments-by-line code-str))
         (bindings '()))
    (with-temp-buffer
      (insert code-str)
      (goto-char (point-min))
      (while (not (eobp))
        (forward-comment (point-max))
        (unless (eobp)
          (let* ((pos (point))
                 (line-num (line-number-at-pos pos))
                 (form (condition-case _ (read (current-buffer)) (error nil))))
            (when form
              (cond
               ;; (use-package PKG ... :bind ...)
               ((and (listp form) (eq (car form) 'use-package))
                (let* ((pkg (cadr form))
                       (pkg-hint (my/sync-keys--find-hint-for-line line-num hints))
                       (args (cddr form))
                       (bind-args (plist-get args :bind))
                       (bind-keymap-args (plist-get args :bind-keymap)))
                  (unless (plist-get pkg-hint :ignore)
                    ;; Handle :bind-keymap
                    (when bind-keymap-args
                      (let ((bind-pos (save-excursion
                                        (goto-char pos)
                                        (if (search-forward ":bind-keymap" nil t) (point) pos)))
                            (pairs (if (and (listp bind-keymap-args) (listp (car bind-keymap-args)))
                                       bind-keymap-args
                                     (list bind-keymap-args))))
                        (dolist (p pairs)
                          (let* ((k (my/sync-keys--normalize-key (car p)))
                                 (c (my/sync-keys--normalize-cmd (cdr p)))
                                 (search-str (if (stringp (car p))
                                                 (format "\"%s\"" (car p))
                                               (format "%s" (car p))))
                                 (k-line (save-excursion
                                           (goto-char bind-pos)
                                           (if (search-forward search-str nil t)
                                               (line-number-at-pos)
                                             line-num)))
                                 (hint (my/sync-keys--find-hint-for-line k-line hints)))
                            (unless (plist-get hint :ignore)
                              (push (list :key k
                                          :command c
                                          :scope (or (plist-get hint :scope) "Global")
                                          :hint hint
                                          :package pkg
                                          :top-heading top-heading
                                          :sub-heading sub-heading)
                                    bindings))))))
                    ;; Handle :bind
                    (when bind-args
                      (let ((bind-pos (save-excursion
                                        (goto-char pos)
                                        (if (search-forward ":bind" nil t) (point) pos)))
                            (items (if (and (listp bind-args) (consp (car bind-args)))
                                       bind-args
                                     (if (and (listp bind-args) (keywordp (car bind-args)))
                                         bind-args
                                       (list bind-args))))
                            (cur-scope "Global"))
                        (while items
                          (let ((head (car items)))
                            (cond
                             ((eq head :map)
                              (setq cur-scope (my/sync-keys--clean-scope (cadr items)))
                              (setq items (cddr items)))
                             ((consp head)
                              (let* ((k (my/sync-keys--normalize-key (car head)))
                                     (c (my/sync-keys--normalize-cmd (cdr head)))
                                     (search-str (if (stringp (car head))
                                                     (format "\"%s\"" (car head))
                                                   (format "%s" (car head))))
                                     (k-line (save-excursion
                                               (goto-char bind-pos)
                                               (if (search-forward search-str nil t)
                                                   (line-number-at-pos)
                                                 line-num)))
                                     (hint (my/sync-keys--find-hint-for-line k-line hints)))
                                (unless (plist-get hint :ignore)
                                  (push (list :key k
                                              :command c
                                              :scope (or (plist-get hint :scope) cur-scope)
                                              :hint hint
                                              :package pkg
                                              :top-heading top-heading
                                              :sub-heading sub-heading)
                                        bindings)))
                              (setq items (cdr items)))
                             (t (setq items (cdr items)))))))))))

             ;; (global-set-key (kbd "KEY") CMD)
             ((and (listp form) (eq (car form) 'global-set-key))
              (let* ((k (my/sync-keys--normalize-key (nth 1 form)))
                     (c (my/sync-keys--normalize-cmd (nth 2 form)))
                     (hint (my/sync-keys--find-hint-for-line line-num hints)))
                (unless (plist-get hint :ignore)
                  (push (list :key k
                              :command c
                              :scope "Global"
                              :hint hint
                              :top-heading top-heading
                              :sub-heading sub-heading)
                        bindings))))

             ;; (keymap-global-set "KEY" CMD)
             ((and (listp form) (eq (car form) 'keymap-global-set))
              (let* ((k (my/sync-keys--normalize-key (nth 1 form)))
                     (c (my/sync-keys--normalize-cmd (nth 2 form)))
                     (hint (my/sync-keys--find-hint-for-line line-num hints)))
                (unless (plist-get hint :ignore)
                  (push (list :key k
                              :command c
                              :scope "Global"
                              :hint hint
                              :top-heading top-heading
                              :sub-heading sub-heading)
                        bindings))))

             ;; (define-key MAP (kbd "KEY") CMD)
             ((and (listp form) (eq (car form) 'define-key))
              (let* ((m (nth 1 form))
                     (k (my/sync-keys--normalize-key (nth 2 form)))
                     (c (my/sync-keys--normalize-cmd (nth 3 form)))
                     (hint (my/sync-keys--find-hint-for-line line-num hints)))
                (unless (plist-get hint :ignore)
                  (push (list :key k
                              :command c
                              :scope (my/sync-keys--clean-scope m)
                              :hint hint
                              :top-heading top-heading
                              :sub-heading sub-heading)
                        bindings))))

             ;; (defhydra NAME ...)
             ((and (listp form) (eq (car form) 'defhydra))
              (let* ((name (symbol-name (nth 1 form)))
                     (body-name (intern (format "%s/body" name)))
                     (hint (my/sync-keys--find-hint-for-line line-num hints)))
                (unless (plist-get hint :ignore)
                  (push (list :key nil
                              :command body-name
                              :hydra-name name
                              :is-hydra t
                              :scope "Hydra"
                              :hint hint
                              :top-heading top-heading
                              :sub-heading sub-heading)
                        bindings)))))))))
    (nreverse bindings))))

(defun my/sync-keys--resolve-category (binding)
  "Determine the category for BINDING using hints, mappings, or headings."
  (let* ((hint (plist-get binding :hint))
         (hint-cat (plist-get hint :category))
         (top (plist-get binding :top-heading))
         (sub (plist-get binding :sub-heading)))
    (or hint-cat
        (cdr (assoc top my/sync-keys--default-heading-map))
        (cdr (assoc sub my/sync-keys--default-heading-map))
        top
        "Other Keybindings")))

(defun my/sync-keys--extract-all-from-config (config-file)
  "Parse CONFIG-FILE and return all extracted bindings with resolved categories."
  (with-temp-buffer
    (insert-file-contents config-file)
    (org-mode)
    (let* ((ast (org-element-parse-buffer))
           (all-bindings '()))
      (org-element-map ast 'src-block
        (lambda (b)
          (when (and (string= (org-element-property :language b) "emacs-lisp")
                     (my/sync-keys--is-tangled b))
            (let* ((curr (org-element-property :parent b))
                   (headings '()))
              (while curr
                (when (eq (org-element-type curr) 'headline)
                  (push (org-element-property :raw-value curr) headings))
                (setq curr (org-element-property :parent curr)))
              (let* ((top (car headings))
                     (sub (car (last headings)))
                     (code (org-element-property :value b))
                     (extracted (my/sync-keys--extract-bindings-from-src code top sub)))
                (setq all-bindings (append all-bindings extracted)))))))
      
      ;; Attach resolved category to each binding
      (dolist (b all-bindings)
        (plist-put b :resolved-category (my/sync-keys--resolve-category b)))
      
      ;; Resolve global entry shortcuts for Hydras
      (let ((body-keys (make-hash-table :test 'eq)))
        (dolist (b all-bindings)
          (when (and (plist-get b :key)
                     (string-match "/body$" (symbol-name (plist-get b :command))))
            (puthash (plist-get b :command) (plist-get b :key) body-keys)))
        (dolist (b all-bindings)
          (when (plist-get b :is-hydra)
            (let ((entry-key (gethash (plist-get b :command) body-keys)))
              (when entry-key
                (plist-put b :key entry-key))))))

      all-bindings)))

;;; Reading & Updating keybindings.org

(defun my/sync-keys--parse-org-table-rows (table-element)
  "Parse TABLE-ELEMENT and return list of rows, skipping header and hlines."
  (let ((rows '())
        (is-header t))
    (org-element-map table-element 'table-row
      (lambda (row)
        (cond
         ((eq (org-element-property :type row) 'rule)
          (setq is-header nil))
         ((not is-header)
          (let ((cells (org-element-map row 'table-cell
                         (lambda (c)
                           (string-trim (buffer-substring-no-properties
                                         (org-element-property :contents-begin c)
                                         (org-element-property :contents-end c)))))))
            (when cells
              (push cells rows)))))))
    (nreverse rows)))

(defun my/sync-keys--read-reference (ref-file)
  "Read REF-FILE and return an alist of (SECTION-TITLE . ROWS)."
  (with-temp-buffer
    (insert-file-contents ref-file)
    (org-mode)
    (let* ((ast (org-element-parse-buffer))
           (sections '()))
      (org-element-map ast 'headline
        (lambda (h)
          (when (= (org-element-property :level h) 1)
            (let* ((title (org-element-property :raw-value h))
                   (table (org-element-map h 'table #'identity nil t))
                   (rows (and table (my/sync-keys--parse-org-table-rows table))))
              (push (cons title rows) sections)))))
      (nreverse sections))))

(defun my/sync-keys--insert-row-in-section (cat new-key cmd-name scope hint-desc)
  "Insert a new table row under category CAT in the current buffer."
  (goto-char (point-min))
  (if (re-search-forward (format "^\\*+[ \t]+%s" (regexp-quote cat)) nil t)
      ;; Section found: search for table under this section
      (let ((sec-end (save-excursion
                       (if (re-search-forward "^\\*+[ \t]+" nil t)
                           (line-beginning-position)
                         (point-max)))))
        (if (re-search-forward "^[ \t]*|" sec-end t)
            ;; Table exists: find the end of the table
            (progn
              (forward-line 1)
              (while (and (< (point) sec-end)
                          (looking-at "^[ \t]*|"))
                (forward-line 1))
              (insert (format "| %s | ~%s~ | %s | %s |\n"
                              (my/sync-keys--format-key new-key)
                              cmd-name
                              scope
                              (or hint-desc (format "%s command" cmd-name)))))
          ;; No table under heading: insert new table
          (forward-line 1)
          (insert (format "\n| Shortcut | Command | Scope | Description |\n|----------+---------+-------+-------------|\n| %s | ~%s~ | %s | %s |\n\n"
                          (my/sync-keys--format-key new-key)
                          cmd-name
                          scope
                          (or hint-desc (format "%s command" cmd-name))))))
    ;; Section does not exist: create before Master Hydra Index
    (goto-char (point-min))
    (if (re-search-forward "^\\*+[ \t]+Master Hydra Index" nil t)
        (goto-char (match-beginning 0))
      (goto-char (point-max)))
    (insert (format "* %s\n\n| Shortcut | Command | Scope | Description |\n|----------+---------+-------+-------------|\n| %s | ~%s~ | %s | %s |\n\n"
                    cat
                    (my/sync-keys--format-key new-key)
                    cmd-name
                    scope
                    (or hint-desc (format "%s command" cmd-name))))))

;;; Reconciler Engine

(defun my/sync-keys--reconcile (config-file ref-file &optional dry-run)
  "Reconcile CONFIG-FILE with REF-FILE.
When DRY-RUN is non-nil, return report without modifying files."
  (let* ((config-bindings (my/sync-keys--extract-all-from-config config-file))
         (ref-sections (my/sync-keys--read-reference ref-file))
         (existing-rows (make-hash-table :test 'equal))
         (existing-hydras (make-hash-table :test 'equal))
         (updated-count 0)
         (added-count 0)
         (report-lines '()))
    
    ;; Build lookup of existing rows in keybindings.org
    (dolist (sec ref-sections)
      (let ((sec-name (car sec))
            (rows (cdr sec)))
        (dolist (r rows)
          (if (string= sec-name "Master Hydra Index")
              ;; Format: | Shortcut | Hydra Name | Purpose & Key Heads |
              (let* ((key (my/sync-keys--clean-key (nth 0 r)))
                     (h-name (my/sync-keys--clean-symbol (nth 1 r)))
                     (purpose (nth 2 r))
                     (entry (list :category sec-name :key key :purpose purpose :raw-row r)))
                (puthash h-name entry existing-hydras))
            ;; Regular table: | Shortcut | Command | Scope | Description |
            (when (>= (length r) 4)
              (let* ((key (my/sync-keys--clean-key (nth 0 r)))
                     (cmd (my/sync-keys--clean-symbol (nth 1 r)))
                     (scope (nth 2 r))
                     (desc (nth 3 r))
                     (entry (list :category sec-name :key key :scope scope :desc desc :raw-row r)))
                (puthash cmd entry existing-rows)))))))

    ;; Compare each binding from config.org
    (with-temp-buffer
      (insert-file-contents ref-file)
      (org-mode)

      (dolist (b config-bindings)
        (let* ((cmd-sym (plist-get b :command))
               (cmd-name (my/sync-keys--clean-symbol cmd-sym))
               (new-key (plist-get b :key))
               (scope (plist-get b :scope))
               (cat (plist-get b :resolved-category))
               (hint (plist-get b :hint))
               (hint-desc (plist-get hint :desc))
               (is-hydra (plist-get b :is-hydra))
               (hydra-name (or (plist-get b :hydra-name)
                               (and (string-match "\\(.*\\)/body$" cmd-name)
                                    (match-string 1 cmd-name)))))
          
          (cond
           ;; 1. Hydra entry (either defhydra or a command ending in /body)
           ((or is-hydra (string-match "/body$" cmd-name))
            (when (and hydra-name new-key)
              (let ((existing (gethash hydra-name existing-hydras)))
                (if existing
                    (let ((old-key (plist-get existing :key)))
                      (unless (or (string= old-key new-key)
                                  (string-match-p (regexp-quote new-key) old-key))
                        (setq updated-count (1+ updated-count))
                        (push (format "UPDATE HYDRA: %s shortcut ~%s~ -> ~%s~" hydra-name old-key new-key) report-lines)
                        (unless dry-run
                          (goto-char (point-min))
                          (while (re-search-forward (format "^[ \t]*|\\([ \t]*~?[^|]+~?[ \t]*\\)|[ \t]*~?%s~?[ \t]*|" (regexp-quote hydra-name)) nil t)
                            (replace-match (format "| %s | ~%s~ |" (my/sync-keys--format-key new-key) hydra-name))))))
                  ;; New Hydra not in Master Hydra Index
                  (setq added-count (1+ added-count))
                  (push (format "ADD HYDRA: %s (~%s~)" hydra-name new-key) report-lines)
                  (unless dry-run
                    (goto-char (point-min))
                    (when (re-search-forward "^\\*+[ \t]+Master Hydra Index" nil t)
                      (let ((sec-end (save-excursion
                                       (if (re-search-forward "^\\*+[ \t]+" nil t)
                                           (line-beginning-position)
                                         (point-max)))))
                        (if (re-search-forward "^[ \t]*|" sec-end t)
                            (progn
                              (forward-line 1)
                              (while (and (< (point) sec-end)
                                          (looking-at "^[ \t]*|"))
                                (forward-line 1))
                              (insert (format "| %s | ~%s~ | %s |\n"
                                              (my/sync-keys--format-key new-key)
                                              hydra-name
                                              (or hint-desc (format "Transient controller for %s" hydra-name)))))
                          (forward-line 1)
                          (insert (format "\n| Shortcut | Hydra Name | Purpose & Key Heads |\n|----------+------------+---------------------|\n| %s | ~%s~ | %s |\n"
                                          (my/sync-keys--format-key new-key)
                                          hydra-name
                                          (or hint-desc (format "Transient controller for %s" hydra-name))))))))))))

           ;; 2. Regular command binding
           ((and cmd-name new-key (not (string= cmd-name "lambda")))
            (let ((existing (gethash cmd-name existing-rows)))
              (if existing
                  (let ((old-key (plist-get existing :key)))
                    (unless (or (string= old-key new-key)
                                (string-match-p (regexp-quote new-key) old-key))
                      (setq updated-count (1+ updated-count))
                      (push (format "UPDATE: %s shortcut ~%s~ -> ~%s~ (Section: %s)"
                                    cmd-name old-key new-key (plist-get existing :category))
                            report-lines)
                      (unless dry-run
                        (goto-char (point-min))
                        (while (re-search-forward (format "^[ \t]*|\\([ \t]*~?[^|]+~?[ \t]*\\)|[ \t]*~?%s~?[ \t]*|" (regexp-quote cmd-name)) nil t)
                          (replace-match (format "| %s | ~%s~ |" (my/sync-keys--format-key new-key) cmd-name))))))
                ;; New command not in keybindings.org
                (setq added-count (1+ added-count))
                (push (format "ADD: %s (~%s~ in %s)" cmd-name new-key cat) report-lines)
                (unless dry-run
                  (my/sync-keys--insert-row-in-section cat new-key cmd-name scope hint-desc))))))))

      ;; Re-align all Org tables if not dry-run
      (unless dry-run
        (goto-char (point-min))
        (while (re-search-forward "^[ \t]*|---" nil t)
          (org-table-align))
        (write-region (point-min) (point-max) ref-file nil 'quiet)))

    (list :updated updated-count
          :added added-count
          :report (nreverse report-lines))))

;;; Clash & Conflict Detection

(defun my/sync-keys--split-key-chords (key-str)
  "Split KEY-STR into individual chords/keys (e.g. \"C-c p f\" -> (\"C-c\" \"p\" \"f\"))."
  (when (stringp key-str)
    (split-string (string-trim key-str) "[ \t]+" t)))

(defun my/sync-keys--is-chord-prefix (prefix-chords full-chords)
  "Return non-nil if PREFIX-CHORDS is a strict prefix sequence of FULL-CHORDS."
  (and (< (length prefix-chords) (length full-chords))
       (let ((matches t)
             (i 0))
         (while (and matches (< i (length prefix-chords)))
           (unless (string= (nth i prefix-chords) (nth i full-chords))
             (setq matches nil))
           (setq i (1+ i)))
         matches)))

(defun my/sync-keys--is-keymap-symbol (sym)
  "Return non-nil if SYM represents a keymap or hydra dispatcher."
  (when sym
    (let ((name (symbol-name sym)))
      (or (string-match-p "\\(-map\\|-command-map\\)$" name)
          (string-match-p "/body$" name)
          (memq sym '(ctl-x-map mode-specific-map help-map esc-map))))))

(defun my/sync-keys--detect-clashes (config-file)
  "Analyze CONFIG-FILE and detect keybinding collisions.
Checks for same-scope duplicate keys, prefix conflicts, and
cross-scope shadowing."
  (let* ((bindings (my/sync-keys--extract-all-from-config config-file))
         ;; Filter out bindings marked with @ignore or missing keys
         (active-bindings (cl-remove-if (lambda (b)
                                          (or (null (plist-get b :key))
                                              (string= (plist-get b :key) "nil")
                                              (plist-get (plist-get b :hint) :ignore)))
                                        bindings))
         (by-scope-and-key (make-hash-table :test 'equal))
         (global-keys (make-hash-table :test 'equal))
         (direct-clashes '())
         (prefix-clashes '())
         (cross-shadows '()))

    ;; 1. Direct Same-Scope Collisions
    (dolist (b active-bindings)
      (let* ((k (plist-get b :key))
             (s (plist-get b :scope))
             (slot (format "%s::%s" s k)))
        (puthash slot (cons b (gethash slot by-scope-and-key)) by-scope-and-key)
        (when (string= s "Global")
          (puthash k b global-keys))))

    (maphash
     (lambda (_slot blist)
       (let* ((cmds (delete-dups (mapcar (lambda (x) (plist-get x :command)) blist))))
         (when (> (length cmds) 1)
           (let ((first-b (car blist)))
             (push (list :key (plist-get first-b :key)
                         :scope (plist-get first-b :scope)
                         :commands cmds
                         :bindings (reverse blist))
                   direct-clashes)))))
     by-scope-and-key)

    ;; 2. Prefix vs. Leaf Shadowing
    ;; If Command A is bound to "C-c a" (non-keymap) and Command B is bound to "C-c a b"
    (dolist (b1 active-bindings)
      (let ((k1 (plist-get b1 :key))
            (c1 (plist-get b1 :command))
            (s1 (plist-get b1 :scope)))
        (unless (my/sync-keys--is-keymap-symbol c1)
          (let ((chords1 (my/sync-keys--split-key-chords k1)))
            (dolist (b2 active-bindings)
              (let ((k2 (plist-get b2 :key))
                    (c2 (plist-get b2 :command))
                    (s2 (plist-get b2 :scope)))
                (when (and (or (string= s1 s2)
                               (string= s1 "Global")
                               (string= s2 "Global"))
                           (not (eq c1 c2))
                           (my/sync-keys--is-chord-prefix chords1 (my/sync-keys--split-key-chords k2)))
                  (push (list :prefix-key k1
                              :prefix-cmd c1
                              :prefix-scope s1
                              :leaf-key k2
                              :leaf-cmd c2
                              :leaf-scope s2)
                        prefix-clashes))))))))

    ;; 3. Cross-Scope Shadowing (Informational)
    ;; When a mode-map overrides a global binding with a different command
    (dolist (b active-bindings)
      (let ((s (plist-get b :scope))
            (k (plist-get b :key))
            (c (plist-get b :command)))
        (when (and (not (string= s "Global"))
                   (not (string= s "Hydra"))
                   k)
          (let ((global-b (gethash k global-keys)))
            (when (and global-b
                       (not (eq c (plist-get global-b :command)))
                       (not (my/sync-keys--is-keymap-symbol c)))
              (push (list :key k
                          :global-cmd (plist-get global-b :command)
                          :global-package (plist-get global-b :package)
                          :mode-scope s
                          :mode-cmd c
                          :mode-package (plist-get b :package))
                    cross-shadows))))))

    (list :direct (nreverse direct-clashes)
          :prefix (nreverse prefix-clashes)
          :shadows (nreverse cross-shadows))))

(defun my/sync-keys--format-clashes (clashes)
  "Format CLASHES plist into a human-readable report string."
  (let* ((direct (plist-get clashes :direct))
         (prefix (plist-get clashes :prefix))
         (shadows (plist-get clashes :shadows))
         (lines '()))
    (push "======================================================================" lines)
    (push "KEYBINDING CLASH & SHADOW ANALYSIS" lines)
    (push "======================================================================" lines)
    (push (format "\n[1. DIRECT CONFLICTS IN SAME SCOPE] (%d detected)" (length direct)) lines)
    (if (null direct)
        (push "  ✓ No direct key collisions found. All same-scope bindings are unique." lines)
      (dolist (c direct)
        (push (format "  ✗ Shortcut ~%s~ in Scope [%s]:" (plist-get c :key) (plist-get c :scope)) lines)
        (dolist (b (plist-get c :bindings))
          (push (format "    - `%s` (package: %s, section: %s)"
                        (plist-get b :command)
                        (or (plist-get b :package) "core/emacs")
                        (or (plist-get b :top-heading) "Unknown"))
                lines))
        (push "    Resolution: Reassign one shortcut or annotate with \"; @ignore\"." lines)))
    (push (format "\n[2. PREFIX VS. LEAF SHADOWING] (%d detected)" (length prefix)) lines)
    (if (null prefix)
        (push "  ✓ No prefix collisions found. No regular commands shadow prefix chords." lines)
      (dolist (p prefix)
        (push (format "  ✗ Prefix collision between ~%s~ and ~%s~:"
                      (plist-get p :prefix-key) (plist-get p :leaf-key))
              lines)
        (push (format "    - Prefix: `%s` [%s]" (plist-get p :prefix-cmd) (plist-get p :prefix-scope)) lines)
        (push (format "    - Leaf:   `%s` [%s]" (plist-get p :leaf-cmd) (plist-get p :leaf-scope)) lines)
        (push "    Resolution: A command cannot be bound to a prefix of another chord unless it is a keymap dispatcher." lines)))
    (push (format "\n[3. CROSS-SCOPE SHADOWING] (%d informational)" (length shadows)) lines)
    (if (null shadows)
        (push "  ✓ No cross-scope shadowing detected." lines)
      (dolist (s shadows)
        (push (format "  • Shortcut ~%s~:" (plist-get s :key)) lines)
        (push (format "    - Global: `%s` (package: %s)"
                      (plist-get s :global-cmd)
                      (or (plist-get s :global-package) "core/emacs"))
              lines)
        (push (format "    - Mode:   `%s` in [%s] (package: %s)"
                      (plist-get s :mode-cmd)
                      (plist-get s :mode-scope)
                      (or (plist-get s :mode-package) "unknown"))
              lines)
        (push "    (Note: Mode-local maps intentionally override global bindings)" lines)))
    (push "\n======================================================================" lines)
    (string-join (nreverse lines) "\n")))

;;; User-Facing Interactive Commands

;;;###autoload
(defun my/sync-keybindings (&optional dry-run)
  "Synchronize `keybindings.org` with keybindings defined in `config.org`.
With prefix argument DRY-RUN, report changes without modifying the file."
  (interactive "P")
  (let* ((config (expand-file-name my/sync-keybindings-config-file user-emacs-directory))
         (ref (expand-file-name my/sync-keybindings-ref-file user-emacs-directory)))
    (unless (file-exists-p config)
      (user-error "Configuration file %s does not exist" config))
    (unless (file-exists-p ref)
      (user-error "Reference file %s does not exist" ref))
    (let* ((res (my/sync-keys--reconcile config ref dry-run))
           (updated (plist-get res :updated))
           (added (plist-get res :added))
           (report (plist-get res :report)))
      (if (and (= updated 0) (= added 0))
          (message "✓ Keybindings reference is already up-to-date with config.org.")
        (with-output-to-temp-buffer "*Keybindings Sync Report*"
          (princ (format "%s Keybindings Reference Report\n" (if dry-run "[DRY-RUN]" "[UPDATED]")))
          (princ (format "Updated: %d | Added: %d\n" updated added))
          (princ "========================================\n\n")
          (dolist (line report)
            (princ (format "• %s\n" line))))
        (message "%s: %d shortcuts updated, %d bindings added. See *Keybindings Sync Report*"
                 (if dry-run "Dry-run check" "Sync complete") updated added)))))

;;;###autoload
(defun my/check-key-clashes ()
  "Analyze configuration for keybinding clashes and display a report."
  (interactive)
  (let* ((config (expand-file-name my/sync-keybindings-config-file user-emacs-directory)))
    (unless (file-exists-p config)
      (user-error "Configuration file %s does not exist" config))
    (let* ((clashes (my/sync-keys--detect-clashes config))
           (report (my/sync-keys--format-clashes clashes))
           (direct-count (length (plist-get clashes :direct)))
           (prefix-count (length (plist-get clashes :prefix))))
      (with-output-to-temp-buffer "*Keybinding Clashes*"
        (princ report))
      (if (and (= direct-count 0) (= prefix-count 0))
          (message "✓ No keybinding collisions found.")
        (message "⚠ Found %d direct conflict(s) and %d prefix collision(s). See *Keybinding Clashes*"
                 direct-count prefix-count)))))

;;; CLI Entry Point for Makefile

(defun my/sync-keybindings-cli ()
  "Batch mode entry point for Makefile integration."
  (let* ((config (or (getenv "CONFIG_ORG") "config.org"))
         (ref (or (getenv "KEYBINDINGS_ORG") "keybindings.org"))
         (check-clashes-only (or (member "--clashes" command-line-args-left)
                                 (member "--check-clashes" command-line-args-left)))
         (dry-run (member "--check" command-line-args-left)))
    (unless (file-exists-p config)
      (princ (format "ERROR: %s not found\n" config))
      (kill-emacs 1))

    ;; Mode A: Check clashes only
    (if check-clashes-only
        (let* ((clashes (my/sync-keys--detect-clashes config))
               (direct (plist-get clashes :direct))
               (prefix (plist-get clashes :prefix)))
          (princ (my/sync-keys--format-clashes clashes))
          (princ "\n")
          (if (or direct prefix)
              (kill-emacs 1)
            (kill-emacs 0)))

      ;; Mode B: Sync or Check reference file
      (unless (file-exists-p ref)
        (princ (format "ERROR: %s not found\n" ref))
        (kill-emacs 1))
      (princ (format "Scanning %s for keybindings and comment hints...\n" config))
      (let* ((res (my/sync-keys--reconcile config ref dry-run))
             (updated (plist-get res :updated))
             (added (plist-get res :added))
             (report (plist-get res :report))
             (clashes (and dry-run (my/sync-keys--detect-clashes config)))
             (direct (and clashes (plist-get clashes :direct)))
             (prefix (and clashes (plist-get clashes :prefix))))
        (if (and (= updated 0) (= added 0))
            (princ (format "✓ %s is already up-to-date.\n" ref))
          (princ (format "%s Summary: %d updated, %d added.\n"
                         (if dry-run "Check" "Sync") updated added))
          (dolist (line report)
            (princ (format "  - %s\n" line))))
        (when dry-run
          (if (or direct prefix)
              (progn
                (princ "\n")
                (princ (my/sync-keys--format-clashes clashes))
                (princ "\n")
                (kill-emacs 1))
            (princ "✓ No keybinding clashes detected.\n")))
        (kill-emacs 0)))))

(provide 'sync-keybindings)
;;; sync-keybindings.el ends here
