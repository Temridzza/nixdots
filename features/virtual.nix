{ config, lib, pkgs, inputs, ... }:
{
   environment.systemPackages = with pkgs; [

    # виртуализация с аппартаной поддержкой
    qemu
    virt-manager
    virt-viewer
    spice
    spice-gtk
    cdrkit
  ];

  # для virtualBox
  virtualisation.libvirtd.enable = true;
  programs.virt-manager.enable = true;
}