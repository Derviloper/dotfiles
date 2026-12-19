# Graphical workstation.
{ lib, pkgs, ... }:
{
  imports = [
    ./base.nix
    ../modules/nixos/desktop/file-manager.nix
    ../modules/nixos/desktop/fonts.nix
    # Off unless local.hidpi.scale is set, normally from local/nixos/<host>.nix.
    ../modules/nixos/desktop/hidpi.nix
    ../modules/nixos/desktop/sound.nix
    ../modules/nixos/desktop/xserver.nix
    ../modules/nixos/nix-ld.nix
  ];

  # German regional formats with an English UI. Headless hosts have no use for
  # these, so they stay out of modules/nixos/locale.nix.
  i18n.extraLocaleSettings = {
    LC_ADDRESS = "de_DE.UTF-8";
    LC_IDENTIFICATION = "de_DE.UTF-8";
    LC_MEASUREMENT = "de_DE.UTF-8";
    LC_MONETARY = "de_DE.UTF-8";
    LC_NAME = "de_DE.UTF-8";
    LC_NUMERIC = "de_DE.UTF-8";
    LC_PAPER = "de_DE.UTF-8";
    LC_TELEPHONE = "de_DE.UTF-8";
    LC_TIME = "de_DE.UTF-8";
  };

  # The servers' host keys are committed, so trust exactly those instead of
  # whatever answers first. Matched by name: modules/home/ssh.nix sets
  # HostKeyAlias, since the address may come from ~/.ssh/config.local.
  programs.ssh.knownHosts = lib.genAttrs [ "homelab" "server01" ] (host: {
    publicKeyFile = ../hosts/${host}/secrets/ssh_host_ed25519_key.pub;
  });

  # home-manager's direnv integration hooks into its own zsh module, but zsh is
  # configured at system level here so root gets the same shell -- so the hook
  # belongs here. mkAfter keeps it behind p10k's instant-prompt block.
  programs.zsh.interactiveShellInit = lib.mkAfter ''
    eval "$(${pkgs.direnv}/bin/direnv hook zsh)"
  '';
}
