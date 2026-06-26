# features/gaming.nix
{ pkgs, ... }:
{
  programs.steam = {
    enable = true;
    remotePlay.openFirewall = true;
    dedicatedServer.openFirewall = true;
    gamescopeSession.enable = true;
    package = pkgs.steam;
  };

  environment.systemPackages = with pkgs; [
    steam
    gamescope # steam оболочка
    steam-run
  ];

  nixpkgs.config.allowUnfree = true;

  security.wrappers.bwrap = {
    source = "${pkgs.bubblewrap}/bin/bwrap";
    owner = "root";
    group = "root";
    setuid = true;
  };

  programs.gamemode = {
    enable = true;

    settings = {
      scripts = {
        start = ''
          ${pkgs.systemd}/bin/systemd-run --user --collect \
            ${pkgs.power-profiles-daemon}/bin/powerprofilesctl set performance
        '';

        end = ''
          ${pkgs.systemd}/bin/systemd-run --user --collect \
            ${pkgs.power-profiles-daemon}/bin/powerprofilesctl set power-saver
        '';
      };
    };
  };
  
}