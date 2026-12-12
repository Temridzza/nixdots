{ config, lib, pkgs, inputs, ... }:
{
    # =========================================================
  # 🖥️ Графика и Wayland
  # =========================================================
  services.xserver = {
    enable = true;

    displayManager.startx.enable = true;

    desktopManager.lxqt.enable = true;
  };

  # =========================================================
  # 🧰 Системные пакеты
  # =========================================================
  environment.systemPackages = with pkgs; [
    # для LXQt
    lxqt.lxqt-session
    xinit
    xorgserver
    openbox   

    # privoxy  # перенаправление socks5 в http прокси для игр с поддержкой только http прокси (например, steam)
    google-chrome
    
  ];
  # programs.dconf.enable = true;

  # services.privoxy = {
  #   enable = true;

  #   settings = {
  #     listen-address = "0.0.0.0:8118";

  #     forward-socks5 = "/ 127.0.0.1:9050 .";
  #   };
  # };

<<<<<<< HEAD
  # для virt-manage
  # virtualisation.libvirtd.enable = true;
  # programs.virt-manager.enable = true;
=======
>>>>>>> main
  
}