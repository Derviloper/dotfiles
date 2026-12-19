{
  config,
  lib,
  pkgs,
  username,
  ...
}:
let
  # The chart version Argo CD runs itself at: the first targetRevision in its
  # Application, the chart source (the second is the git ref for $values).
  argocdVersion = lib.head (
    lib.concatLists (
      lib.filter (m: m != null) (
        map (builtins.match " *targetRevision: ([0-9][^ ]*)") (
          lib.splitString "\n" (builtins.readFile ../../kubernetes/cluster01/argocd/application.yaml)
        )
      )
    )
  );
in
{
  imports = [
    ./disko.nix
    ./hardware.nix
    ../../profiles/server.nix
  ];

  time.timeZone = "Etc/UTC";

  sops.secrets."sealed-secrets-key.yaml" = {
    sopsFile = ./secrets/sealed-secrets-key.yaml;
    key = "";
  };

  boot.loader.grub = {
    efiSupport = true;
    efiInstallAsRemovable = true;
  };

  services = {
    k3s = {
      enable = true;
      role = "server";

      # Pinned so a nixpkgs bump cannot move the control plane inside an unrelated
      # deploy. Bump as its own change, one minor at a time -- k3s does not
      # support downgrades.
      package = pkgs.k3s_1_36;

      disable = [ "traefik" ];

      # The control plane runs outside any pod, so without reservations kubelet
      # hands its memory to pods and evicts only once the node is already short.
      extraFlags = [
        "--kubelet-arg=system-reserved=cpu=250m,memory=768Mi"
        "--kubelet-arg=kube-reserved=cpu=250m,memory=1Gi"
        "--kubelet-arg=eviction-hard=memory.available<500Mi,nodefs.available<10%"
      ];

      autoDeployCharts = {
        argocd = {
          name = "argo-cd";
          repo = "https://argoproj.github.io/argo-helm";
          # The *bootstrap* Argo CD, installed by NixOS before Argo CD manages
          # itself, at the version that Argo CD then manages -- one release, so
          # the two must never differ. A Renovate bump of that Application
          # therefore fails this build until the hash is refreshed from the `got:`
          # value in the mismatch error of:
          #   nix build .#nixosConfigurations.server01.config.system.build.toplevel
          version = argocdVersion;
          hash = "sha256-+X2zrOdw9eE3oh/g+qpLW4SSdpkcQGLB6IrOi2wUfSI=";
          targetNamespace = "argocd";
          createNamespace = true;
          values = {
            configs.secret.annotations."sealedsecrets.bitnami.com/managed" = "true";
            # Whatever kubernetes/cluster01/argocd/values.yaml disables, disable here
            # too: Argo CD tracks its resources by annotation and never removes what
            # this release creates.
            dex.enabled = false;
            notifications.enabled = false;
          };
          # Argo CD creates whatever a new chart version adds, without Helm's
          # ownership metadata, and Helm refuses to upgrade over such objects.
          extraFieldDefinitions.spec.takeOwnership = true;
        };
      };

      manifests = {
        sealed-secret-key.source = config.sops.secrets."sealed-secrets-key.yaml".path;
        applications.source = ../../kubernetes/cluster01/applications.yaml;
      };
    };

    # Bans SIP scanners on the asterisk pod, which writes its security log here
    # through a hostPath. Extends the stock [asterisk] jail (its filter, maxretry
    # 10 in 10m, a ban on TCP and UDP). The filter matches failed auths only, but
    # a handset with a wrong password, e.g. after a reset, trips it too.
    fail2ban.jails.asterisk.settings = {
      logpath = "/var/log/asterisk/security";
      # The module defaults to the journal, which never sees container output.
      backend = "auto";
      port = 5160;
      # Short for a misconfigured handset; modules/nixos/openssh.nix doubles it
      # for scanners that come back.
      bantime = "1h";
    };

    logrotate.settings.asterisk = {
      files = "/var/log/asterisk/security";
      frequency = "daily";
      rotate = 7;
      compress = true;
      missingok = true;
      notifempty = true;
      # Asterisk holds the file open and never reopens it on its own.
      copytruncate = true;
    };
  };

  # uid 1000 is the container's asterisk user, so the entrypoint's chown leaves
  # this alone. The file must exist before the jail starts: fail2ban refuses to
  # start at all over a missing logpath, which would take the sshd jail with it.
  systemd.tmpfiles.rules = [
    "d /var/log/asterisk 0755 1000 1000 -"
    "f /var/log/asterisk/security 0644 1000 1000 -"
  ];

  networking = {
    firewall = {
      allowedTCPPorts = [
        22 # ssh
        80 # http
        443 # https
        # Not 6443: the API server is cluster-admin and only ever needed from the
        # admin's machine, so it goes through `just tunnel`. Pods still reach it
        # through the pod-network rule below.
      ];
      # The asterisk pod runs with hostNetwork, so this chain is its entire
      # exposure surface. Keep in step with kubernetes/cluster01/asterisk/values.yaml.
      allowedUDPPorts = [
        5160 # Asterisk SIP signalling
      ];
      allowedUDPPortRanges = [
        {
          from = 10000;
          to = 10099;
        } # Asterisk RTP media
      ];
      allowPing = true;
      pingLimit = "2/second";
      extraInputRules = ''
        ip saddr 10.42.0.0/16 accept
      '';
    };

    nftables.enable = true;
  };

  # The authorized key comes from profiles/base.nix.
  users.users.${username} = {
    isNormalUser = true;
    extraGroups = [ "wheel" ];
  };

  nix.settings.max-jobs = 4;

  system.stateVersion = "25.11";
}
