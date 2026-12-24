{
  config,
  inputs,
  pkgs,
  username,
  ...
}:
let
  # influxdb2's provisioning reads the password and HA token files as the service
  # user, not through LoadCredential, and re-applies both on every start -- hence
  # owner and restart. adminToken only seeds the first setup (docs/secrets.md).
  influxSecret = {
    owner = "influxdb2";
    restartUnits = [ "influxdb2.service" ];
  };

  haIp = "192.168.178.206"; # the HAOS VM's DHCP reservation
  haUrl = "http://${haIp}:8123";

  # On the HDD. Every unit that writes here has RequiresMountsFor= on it, so with
  # the disk missing it fails instead of filling the SSD under the mount point.
  backupDir = "/mnt/hdd/backups";
  haBackupDir = "${backupDir}/homeassistant";
in
{
  imports = [
    ./disko.nix
    ./hardware.nix
    ../../profiles/server.nix
    ../../modules/nixos/autodarts.nix
    ../../modules/nixos/kiosk.nix
    ../../modules/nixos/libvirt-haos.nix
    ../../modules/nixos/tailscale.nix
  ];

  # The touch display on HDMI (docs/homelab-haos.md), with the scoreboard of the
  # dartboard whose cameras run here (docs/homelab-autodarts.md).
  local.kiosk = {
    pages = [
      {
        name = "homeassistant";
        label = "Home Assistant";
        url = haUrl;
      }
      {
        name = "darts";
        label = "Darts";
        url = "https://play.autodarts.io";
      }
    ];
    presence = config.sops.templates.kiosk-presence.path;
  };

  sops = {
    defaultSopsFile = ./secrets/sops.yaml;
    secrets = {
      "haos/mac" = { };
      "tailscale/oauthSecret" = { };
      "cloudflared/credentials".restartUnits = [ "cloudflared-tunnel-homelab.service" ];
      "influxdb2/adminPassword" = influxSecret;
      "influxdb2/adminToken" = influxSecret;
      "influxdb2/homeassistantToken" = influxSecret;
      "mqtt/password" = { };
    };
    # mosquitto_sub options, one per line. No blank lines: its parser reads out of
    # bounds on them.
    templates.kiosk-presence = {
      owner = username;
      content = ''
        -h ${haIp}
        -u mqtt
        -P ${config.sops.placeholder."mqtt/password"}
        -t presence/display/state
        -q 1
      '';
    };
  };

  boot.loader = {
    systemd-boot.enable = true;
    efi.canTouchEfiVariables = true;
  };

  # External 4 TB USB HDD. Deliberately not in disko.nix, which would wipe it on
  # `just install`. nofail: a missing disk must not drop this keyboardless box --
  # and the HAOS VM with it -- into emergency mode. It holds backups, never live
  # service state: its USB link has wedged before and left it read-only
  # (docs/homelab-haos.md).
  fileSystems = {
    "/mnt/hdd" = {
      device = "/dev/disk/by-uuid/7d9d8d81-8ad9-4eaa-8744-553069aabed0";
      fsType = "ext4";
      options = [
        "nofail"
        "noatime"
      ];
    };
  };

  # Turn the physical NIC into a bridge port so VMs can attach directly to the
  # LAN. The host's IP moves from enp2s0 onto br0 (DHCP). enp1s0 is unused.
  networking = {
    useDHCP = false;
    bridges.br0.interfaces = [ "enp2s0" ];
    interfaces.br0.useDHCP = true;

    firewall.allowedTCPPorts = [ 22 ];

    # Services the HAOS VM reaches over the bridge, so not opened on tailscale0:
    # Glances has no auth and lists every process's command line, and InfluxDB is
    # plain HTTP.
    firewall.interfaces.br0.allowedTCPPorts = [
      config.services.glances.port
      8086 # influxdb2's default http-bind-address
      2049 # NFSv4, Home Assistant's backup share
    ];
  };

  services = {
    # X leaves an output dark if it was disconnected when X started, and the
    # touch panel can come up later -- it took 28s after a move. Its touch
    # controller only powers up with a signal, so nothing could wake it. Drive
    # the panel's output from the start instead.
    xserver.xrandrHeads = [
      {
        output = "HDMI-1";
        monitorConfig = ''
          Option "Enable" "true"
          Option "PreferredMode" "1920x1080"
        '';
      }
    ];

    # Host metrics for Home Assistant's Glances integration, which reads REST API
    # v4 and v3 only -- hence Glances 4 from the pinned nixpkgs (flake.nix). The
    # explicit bind is for Glances 5, which listens on 127.0.0.1 by default; the
    # firewall above limits the port to br0 either way.
    glances = {
      enable = true;
      package = inputs.nixpkgs-glances.legacyPackages.${pkgs.stdenv.hostPlatform.system}.glances;
      extraArgs = [
        "--webserver"
        "--bind"
        "0.0.0.0"
      ];
    };

    # Long-term history for Home Assistant (docs/homelab-haos.md), on the internal
    # SSD: on the USB HDD above it went read-only once the drive's link wedged.
    # The org, bucket and HA's write token are provisioned from sops, so a
    # reinstall needs no clicking through the UI and HA's token keeps working.
    influxdb2 = {
      enable = true;
      settings.reporting-disabled = true;
      provision = {
        enable = true;
        initialSetup = {
          organization = "homelab";
          bucket = "homeassistant";
          passwordFile = config.sops.secrets."influxdb2/adminPassword".path;
          tokenFile = config.sops.secrets."influxdb2/adminToken".path;
        };
        organizations.homelab.auths.homeassistant = {
          description = "Home Assistant";
          writeBuckets = [ "homeassistant" ];
          tokenFile = config.sops.secrets."influxdb2/homeassistantToken".path;
        };
      };
    };

    # Network storage for Home Assistant's own backups (docs/homelab-haos.md).
    # NFSv4 only, so 2049 is the one port needed. Only the VM may mount it, and
    # every write lands as ha-backup rather than root. An address is enough of a
    # gate because HA encrypts its backups.
    nfs = {
      server = {
        enable = true;
        exports = ''
          ${haBackupDir} ${haIp}(rw,all_squash,anonuid=${toString config.users.users.ha-backup.uid},anongid=${toString config.users.groups.ha-backup.gid})
        '';
      };
      settings.nfsd.vers3 = false;
    };

    # Home Assistant from the internet over an outbound-only tunnel, so nothing is
    # opened on the router or here (docs/homelab-haos.md). Named rather than keyed
    # by tunnel ID: cloudflared reads the ID from the credentials file.
    cloudflared = {
      enable = true;
      tunnels.homelab = {
        credentialsFile = config.sops.secrets."cloudflared/credentials".path;
        ingress."ha.derviloper.de" = haUrl;
        default = "http_status:404";
      };
    };

    avahi = {
      enable = true;
      nssmdns4 = true;
      openFirewall = true;
      settings.publish = {
        disable-publishing = false;
        publish-addresses = true;
        publish-workstation = true;
      };
    };
  };

  systemd = {
    services = {
      # Nightly full backup of InfluxDB, the newest 30 kept; restore with
      # `influx restore --full` (docs/homelab-haos.md). The admin token is the
      # operator token that `influx backup` needs.
      influxdb2-backup = {
        description = "Back up InfluxDB to the HDD";
        startAt = "*-*-* 03:30:00";
        unitConfig.RequiresMountsFor = [ backupDir ];
        path = [ pkgs.influxdb2-cli ];
        serviceConfig.Type = "oneshot";
        script = ''
          dir=${backupDir}/influxdb2
          install -d -m 0700 "$dir"

          # A backup gets its dated name only once complete.
          rm -rf "$dir/.partial"
          INFLUX_TOKEN=$(< ${config.sops.secrets."influxdb2/adminToken".path}) \
            influx backup --host http://127.0.0.1:8086 "$dir/.partial"
          mv "$dir/.partial" "$dir/$(date +%Y-%m-%dT%H%M%S)"

          find "$dir" -mindepth 1 -maxdepth 1 -name '20*' | sort | head -n -30 | xargs -r rm -rf
        '';
      };

      # The share's directory, created only on the mounted HDD. nfs-server
      # requires it, so without the disk there is no share rather than one on the
      # SSD; it runs before nfs-server's exportfs, which skips missing paths.
      ha-backup-share = {
        description = "Create Home Assistant's backup share on the HDD";
        requiredBy = [ "nfs-server.service" ];
        before = [ "nfs-server.service" ];
        unitConfig.RequiresMountsFor = [ backupDir ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = "install -d -m 0700 -o ha-backup -g ha-backup ${haBackupDir}";
      };
    };

    # A night with homelab off still gets its backup at the next boot.
    timers.influxdb2-backup.timerConfig.Persistent = true;
  };

  users = {
    # The authorized key comes from profiles/base.nix.
    users.${username} = {
      isNormalUser = true;
      extraGroups = [
        "wheel"
        "libvirtd"
      ];
    };

    # Owns everything written to Home Assistant's backup share. Fixed ids: the
    # NFS export names them.
    users.ha-backup = {
      isSystemUser = true;
      group = "ha-backup";
      uid = 900;
    };
    groups.ha-backup.gid = 900;
  };

  system.stateVersion = "26.05";
}
