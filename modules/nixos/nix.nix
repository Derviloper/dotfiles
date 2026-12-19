{
  nixpkgs.config.allowUnfree = true;

  nix = {
    # Flakes only: nixpkgs comes from the pinned registry (NIX_PATH
    # nixpkgs=flake:nixpkgs), never from a channel.
    channel.enable = false;

    settings = {
      experimental-features = [
        "nix-command"
        "flakes"
      ];
      # deploy-rs pushes locally-built store paths as a wheel user; without this
      # they are rejected as unsigned. Effectively root-equivalent -- see the README.
      trusted-users = [
        "root"
        "@wheel"
      ];
    };

    gc = {
      automatic = true;
      dates = "weekly";
      options = "--delete-older-than 14d";
    };

    optimise.automatic = true;
  };
}
