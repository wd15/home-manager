{ pkgs, hostName, ... }:
let
  isOldLily = hostName == "oldLily";
  emacsFontSize = if isOldLily then 140 else 110;
in
{
  programs.emacs = {
    enable = true;

    package = pkgs.emacs-pgtk;

    extraPackages = epkgs: with epkgs; [
      better-defaults
      material-theme
      afternoon-theme
      yaml
      yaml-mode
      markdown-mode
      ox-pandoc
      use-package
      solarized-theme
      nix-mode
      nixos-options
      python-mode
      elpy
      rainbow-identifiers
      haskell-mode
      git-commit
      melpaPackages.gptel
      melpaPackages.gptel-agent
      (epkgs.melpaBuild rec {
        pname = "gptel-permit";
        version = "20261217.0";
        commit = "47df12d10f780a9d34c3fb779d1733ed71870192";
        src = pkgs.fetchFromGitHub {
          owner = "krvkir";
          repo = "gptel-permit";
          rev = commit;
          hash = "sha256-AmfF9vFUBkFJpvN+pWwEUWhA5D2izSgRSfYtfZFt67E=";
        };
        packageRequires = [ epkgs.melpaPackages.gptel ];
      })
      orderless
      yaml

      # ---- Quarto mode ----
      quarto-mode
      polymode
      poly-markdown
      julia-mode
      poly-R
      request

      # ---- DOOM look/feel ----
      doom-themes
      doom-modeline
      all-the-icons
      nerd-icons
      nerd-icons-completion
      nerd-icons-dired

      # ---- Minibuffer & Completion ----
      vertico
      marginalia
      orderless

      # ---- Minimap + File Tree ----
      minimap
      treemacs
      treemacs-all-the-icons

      # ---- Org & Research----
      org-roam
      org-roam-ui
      pdf-tools
      org-noter
      org-modern
      olivetti
      biblio
      citar
      citar-org-roam

      vterm
      multi-vterm

      magit
      magit-section
      transient
      dash
      s
      f
      compat
      nov
      djvu
      vc-jj

      consult-gh

      jupyter
      envrc
      code-cells

      org-fragtog
    ];

    extraConfig = ''
      ${builtins.readFile ./core.el}
      ${builtins.readFile ./org-mode.el}
      ${builtins.readFile ./bib-pdf.el}
      ${builtins.readFile ./ai.el}

      ;; ---- Dynamic Nix Configuration ----
      ;; This stays in Nix so it can evaluate the emacsFontSize variable
      (set-face-attribute 'default nil
        :font "FiraCode Nerd Font"
        :height ${toString emacsFontSize})

      (load "${./roam-ai.el}" nil t)
    '';
  };
}
