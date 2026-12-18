{
  description = "NixOS configurations for desktop01, homelab, and server01";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

    # Glances 4 for homelab only: Glances 5 serves just REST API v5, which Home
    # Assistant's integration cannot read yet. Drop this once it can.
    nixpkgs-glances.url = "github:NixOS/nixpkgs/nixos-26.05";

    home-manager = {
      url = "github:nix-community/home-manager/release-26.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # An input so flake.lock pins it: it partitions and installs machines, so
    # master-of-the-day is not what you want.
    nixos-anywhere = {
      url = "github:nix-community/nixos-anywhere";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.disko.follows = "disko";
    };

    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    deploy-rs = {
      url = "github:serokell/deploy-rs";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    git-hooks = {
      url = "github:cachix/git-hooks.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Per-machine settings that stay out of git. This stub is empty; the rebuild
    # recipes in the justfile swap in the gitignored local/nixos when it exists.
    local-settings = {
      url = "path:./lib/local-settings";
      flake = false;
    };
  };

  outputs =
    inputs@{
      self,
      nixpkgs,
      deploy-rs,
      treefmt-nix,
      git-hooks,
      ...
    }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      inherit (nixpkgs) lib;

      # The one place a host is declared. Drives both nixosConfigurations and
      # deploy.nodes; a host without `deploy` is rebuilt in place.
      hosts = {
        desktop01.username = "derviloper";

        homelab = {
          username = "admin";
          deploy.sshUser = "admin";
        };

        server01 = {
          username = "admin";
          deploy.sshUser = "admin";
          # The guest builds its own toplevel; flip to false and `nix copy` if it
          # runs short of RAM while k3s is live.
          deploy.remoteBuild = true;
        };
      };

      deployHosts = lib.filterAttrs (_: cfg: cfg ? deploy) hosts;

      treefmtEval = treefmt-nix.lib.evalModule pkgs ./treefmt.nix;

      preCommit = git-hooks.lib.${system}.run {
        src = ./.;
        # Kept byte-identical to nixos-generate-config output; hands off.
        excludes = [ "hosts/.*/hardware\\.nix" ];

        hooks = {
          treefmt.enable = true;
          treefmt.package = treefmtEval.config.build.wrapper;
          statix.enable = true;
          deadnix.enable = true;
          gitleaks.enable = true;
          # .gitleaks.toml allowlists hosts/*/secrets, so this is what stops a
          # decrypted file there from reaching a public repo.
          sops-encrypted = {
            enable = true;
            name = "sops-encrypted";
            files = "^hosts/[^/]+/secrets/";
            excludes = [ "\\.pub$" ];
            entry = toString (
              pkgs.writeShellScript "sops-encrypted" ''
                rc=0
                for f in "$@"; do
                  if ! ${lib.getExe pkgs.sops} filestatus "$f" | ${lib.getExe pkgs.jq} -e .encrypted > /dev/null; then
                    echo "NOT ENCRYPTED: $f" >&2
                    rc=1
                  fi
                done
                exit $rc
              ''
            );
          };
        };
      };
    in
    {
      nixosConfigurations = lib.mapAttrs (
        hostname: cfg:
        import ./lib/mkHost.nix {
          inherit
            inputs
            hostname
            system
            ;
          inherit (cfg) username;
        }
      ) hosts;

      deploy.nodes = lib.mapAttrs (hostname: cfg: {
        hostname = cfg.deploy.hostname or hostname;
        inherit (cfg.deploy) sshUser;
        profiles.system = {
          user = "root";
          remoteBuild = cfg.deploy.remoteBuild or false;
          path = deploy-rs.lib.${system}.activate.nixos self.nixosConfigurations.${hostname};
        };
      }) deployHosts;

      checks.${system} =
        # `nix flake check` only *evaluates* nixosConfigurations; building the
        # toplevels is what catches a package broken on a new nixpkgs.
        lib.mapAttrs' (
          hostname: _:
          lib.nameValuePair "toplevel-${hostname}"
            self.nixosConfigurations.${hostname}.config.system.build.toplevel
        ) hosts
        // (deploy-rs.lib.${system}.deployChecks self.deploy)
        // {
          formatting = treefmtEval.config.build.check self;
          pre-commit = preCommit;
        };

      formatter.${system} = treefmtEval.config.build.wrapper;

      devShells.${system}.default = pkgs.mkShell {
        shellHook = ''
          ${preCommit.shellHook}

          # `nix develop` always lands in bash; hand over to the same zsh + p10k the
          # hosts run, but only when interactive -- `nix develop -c <cmd>` and CI must
          # stay in bash or the command never runs. NO_DEV_ZSH=1 opts out.
          case $- in
            *i*)
              if [ -t 0 ] && [ -z "''${NO_DEV_ZSH:-}" ] && command -v zsh > /dev/null 2>&1; then
                exec zsh
              fi
              ;;
          esac
        '';

        packages =
          preCommit.enabledPackages
          ++ (with pkgs; [
            sops
            age
            ssh-to-age
            deploy-rs.packages.${system}.default
            kubectl
            kubernetes-helm
            kubeseal
            kubeconform
            yq-go
            k9s
            just
            nixfmt
            nvd
            nh
          ]);
      };

      # One attrset rather than three `apps.${system}.<name>` paths: Nix merges
      # static attribute paths but rejects a repeated *dynamic* one.
      apps.${system} = {
        # `deploy.nodes` above builds its activation profiles with deploy-rs.lib
        # from the locked input, so the binary must come from that same revision
        # or the two halves of a deployment diverge. `just deploy` goes through here.
        deploy = {
          type = "app";
          meta.description = "deploy-rs, pinned to this flake's revision";
          program = "${deploy-rs.packages.${system}.default}/bin/deploy";
        };

        nixos-anywhere = {
          type = "app";
          meta.description = "nixos-anywhere, pinned; used by scripts/install.sh";
          program = "${inputs.nixos-anywhere.packages.${system}.default}/bin/nixos-anywhere";
        };

        # Runs *on* the machine being installed, so a bare NixOS ISO needs no
        # checkout and no credentials:
        #   nix --extra-experimental-features "nix-command flakes" \
        #     run github:Derviloper/dotfiles#install -- desktop01
        # `just install <host>` is the other direction, via scripts/install.sh.
        install = {
          type = "app";
          meta.description = "Install a host onto the machine this runs on";
          program = lib.getExe (
            pkgs.writeShellApplication {
              name = "install-host";
              runtimeInputs = [
                pkgs.util-linux
                pkgs.nixos-install-tools
                inputs.disko.packages.${system}.disko
              ];
              text = ''
                if [ $# -ne 1 ]; then
                  echo "usage: install <hostname>" >&2
                  echo "hosts: ${lib.concatStringsSep " " (lib.attrNames hosts)}" >&2
                  exit 1
                fi
                host=$1

                # The ISO enables neither, and a nested nix call does not inherit
                # the flags the outer `nix run` was given.
                nixflags=(--extra-experimental-features "nix-command flakes")

                # Refuse to format a disk the machine does not have, reading the
                # device from the evaluated config so this cannot disagree with disko.
                want=$(nix "''${nixflags[@]}" eval --raw \
                  "${self}#nixosConfigurations.$host.config.disko.devices.disk.main.device")
                have=$(lsblk -dno PATH,SIZE,TYPE | awk '$3 == "disk"')
                # disko may name a /dev/disk/by-id link, while lsblk lists kernel names.
                real=$(readlink -f "$want")

                if ! grep -qE "^''${real}[[:space:]]" <<<"$have"; then
                  echo "ERROR: $host installs to '$want', which this machine does not have." >&2
                  echo "Disks here:" >&2
                  awk '{ print "  " $0 }' <<<"$have" >&2
                  exit 1
                fi

                echo "This ERASES $want ($real) on this machine and installs $host."
                read -r -p "Type the hostname to confirm: " confirm
                if [ "$confirm" != "$host" ]; then
                  echo "aborted" >&2
                  exit 1
                fi

                disko --mode destroy,format,mount --flake "${self}#$host"
                nixos-install --flake "${self}#$host" --no-root-passwd
                echo "Installed. Reboot, then run: just bootstrap <your ssh key>"
              '';
            }
          );
        };
      };
    };
}
