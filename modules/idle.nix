# Tracks how long the guest has been idle and reports it on request. Suspending
# an idle guest is the parent host's job; nothing here does it.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.devbox.idle;
  nixSettings = config.nix.settings;
  autoAllocateUids = nixSettings.auto-allocate-uids or false;
  # Nix's own defaults, which nixpkgs exports nowhere. They cannot be set in
  # nix.settings on the condition above: that recurses.
  startId = nixSettings.start-id or (832 * 1024 * 1024);
  idCount = nixSettings.id-count or (128 * 65536);
  stateDir = "devbox-idle";
  # Apart from the service's own directory, so a hold outlives its restarts.
  holdDir = "devbox-keep-awake";
  nixbld = config.ids.gids.nixbld;

  devbox-idle = pkgs.callPackage ../pkgs/devbox-idle.nix {
    inherit (cfg) processes loadThreshold;
    inherit stateDir holdDir;
    buildGids = [
      {
        first = nixbld;
        last = nixbld;
      }
    ]
    ++ lib.optional autoAllocateUids {
      first = startId;
      last = startId + idCount - 1;
    };
  };
in
{
  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ devbox-idle ];

    # `users` is the default group of a normal user.
    systemd.tmpfiles.rules = [ "d /run/${holdDir} 0775 root users -" ];

    systemd.services.devbox-idle = {
      description = "Devbox idle tracker";
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        ExecStart = "${lib.getExe devbox-idle} track";
        DynamicUser = true;
        RuntimeDirectory = stateDir;
        Restart = "always";
        RestartSec = 5;
      };
    };
  };
}
