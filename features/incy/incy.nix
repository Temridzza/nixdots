{ config, lib, pkgs, inputs, ... }:
{

  # Ярлык Incy в меню приложений
  environment.systemPackages = [
    (pkgs.makeDesktopItem {
      name = "incy";
      desktopName = "Incy";
      comment = "Incy VPN Client";
      exec = "/etc/nixos/features/incy/bin/incy";
      icon = "/etc/nixos/features/incy/lib/incy.png";
      
      categories = [
        "Network"
        "Utility"
      ];
    })
  ];

  # Поддержка динамических бинарников
  programs.nix-ld = {
    enable = true;
    libraries = with pkgs; [
      # ... возможно, здесь уже что-то есть ...
      xorg.libXext
      xorg.libX11
      xorg.libXrender
      xorg.libXtst
      xorg.libXi
      libGL
      fontconfig
    ];
  };
}