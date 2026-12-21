# Everything VMware-specific in one place, so retiring the VM is deleting this
# file and one host directory. Hence the ENS1371 workaround living here rather
# than in modules/nixos/desktop/sound.nix.
{ lib, pkgs, ... }:
{
  virtualisation.vmware.guest.enable = true;

  # Both VMware mounts, /mnt/hgfs and the vmblock one from the NixOS module, are
  # of type `fuse`, for which mount(8) runs `mount.fuse`. nixpkgs dropped FUSE 2,
  # which provided it, and FUSE 3 only ships the helper as `mount.fuse3`.
  system.fsPackages = [
    (pkgs.runCommand "mount-fuse" { } ''
      mkdir -p $out/bin
      ln -s ${lib.getExe' pkgs.fuse3 "mount.fuse3"} $out/bin/mount.fuse
    '')
  ];

  fileSystems."/mnt/hgfs" = {
    device = ".host:/";
    fsType = "fuse./run/current-system/sw/bin/vmhgfs-fuse";
    options = [
      "allow_other"
      "auto_unmount"
      "defaults"
      "gid=100"
      "uid=1000"
      "umask=022"
      "nofail"
      "x-systemd.automount"
      "x-systemd.idle-timeout=60"
      "x-systemd.mount-timeout=5s"
    ];
  };

  # ENS1371 has jittery IRQ delivery and the default 1024-frame period drains
  # before the next interrupt arrives; a larger period absorbs it.
  services.pipewire.wireplumber.extraConfig."51-vmware-alsa-buffers" = {
    "monitor.alsa.rules" = [
      {
        matches = [ { "node.name" = "~alsa_output\\..*"; } ];
        actions.update-props = {
          "api.alsa.period-size" = 2048;
          "api.alsa.headroom" = 8192;
          "session.suspend-timeout-seconds" = 0;
        };
      }
    ];
  };

  # Resize the guest display to match the host window.
  home-manager.sharedModules = [
    {
      systemd.user.services.vmware-autofit = {
        Unit = {
          Description = "Apply preferred resolution to Virtual-1 on RandR changes";
          PartOf = [ "graphical-session.target" ];
          After = [ "graphical-session.target" ];
        };
        Service = {
          ExecStart = lib.getExe (
            pkgs.writeShellApplication {
              name = "vmware-autofit";
              runtimeInputs = with pkgs; [
                xrandr
                xev
              ];
              text = ''
                xrandr --output Virtual-1 --preferred || true
                xev -root -event randr | while IFS= read -r line; do
                  if [[ "$line" == RRScreenChangeNotify* ]]; then
                    xrandr --output Virtual-1 --preferred || true
                  fi
                done
              '';
            }
          );
          Restart = "on-failure";
          RestartSec = 2;
        };
        Install.WantedBy = [ "graphical-session.target" ];
      };
    }
  ];
}
