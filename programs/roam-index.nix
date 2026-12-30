{ pkgs, ... }:

let
  pythonEnv = pkgs.python313.withPackages (ps: [ ps.fastembed ps.numpy ]);
  roamIndex = pkgs.writeShellScriptBin "roam-index" ''
    exec ${pythonEnv}/bin/python3 ${../scripts/roam_index.py} "$@"
  '';
in
{
  home.packages = [ roamIndex ];

  systemd.user.services.roam-index = {
    Unit = {
      Description = "Incrementally update Org-roam hybrid search index";
      OnFailure = [ "notify-failure@%n.service" ];
    };
    Service = {
      Type = "oneshot";
      Nice = 10;
      Environment = [
        "ROAM_INDEX_THREADS=2"
        "OMP_NUM_THREADS=2"
      ];
      MemoryHigh = "1G";
      MemoryMax = "2G";
      ExecStart = "${roamIndex}/bin/roam-index sync";
    };
  };

  systemd.user.timers.roam-index = {
    Unit = {
      Description = "Run Org-roam hybrid search indexer periodically";
    };
    Timer = {
      OnBootSec = "3m";
      OnUnitActiveSec = "10m";
      Persistent = true;
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };
}
