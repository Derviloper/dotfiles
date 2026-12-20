# The Autodarts board client: dart detection from three USB cameras, scored by
# the Autodarts cloud (docs/homelab-autodarts.md).
#
# Upstream ships one closed-source binary and runs it as a user unit for whoever
# installed it -- on this host that would be admin, who has passwordless sudo.
# Here it is a system service for a user of its own, sandboxed. Its local API on
# 3180 has no authentication, so no port is opened for it.
{
  lib,
  pkgs,
  ...
}:
let
  # To bump: take the version from
  # https://releases.autodarts.com/headless/downloads/latest.stable.json, then
  # `nix store prefetch-file <url>` for the hash.
  autodarts = pkgs.stdenv.mkDerivation (finalAttrs: {
    pname = "autodarts";
    version = "3.0.2";

    src = pkgs.fetchurl {
      url = "https://releases.autodarts.com/headless/downloads/autodarts_${finalAttrs.version}_linux-amd64.tar.gz";
      hash = "sha256-jy1YErkB2sz77WM5qg2Ij1yeIhsaGUXSNlsadEbv+SQ=";
    };

    # OpenCV and libstdc++ are linked in; it needs glibc and nothing else.
    nativeBuildInputs = [ pkgs.autoPatchelfHook ];

    installPhase = ''
      runHook preInstall
      install -Dm755 autodarts $out/bin/autodarts
      install -Dm644 ThirdPartyNotices.txt $out/share/doc/autodarts/ThirdPartyNotices.txt
      runHook postInstall
    '';

    meta = {
      description = "Autodarts board client";
      homepage = "https://autodarts.io";
      license = lib.licenses.unfree;
      sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
      platforms = [ "x86_64-linux" ];
      mainProgram = "autodarts";
    };
  });
in
{
  # For the setup TUI, run as the service user (docs/homelab-autodarts.md).
  environment.systemPackages = [ autodarts ];

  # HOME is the state directory, so the service and the setup TUI both find
  # sign-in, cameras and calibration in /var/lib/autodarts/.config/autodarts.
  users = {
    users.autodarts = {
      isSystemUser = true;
      group = "autodarts";
      extraGroups = [ "video" ];
      home = "/var/lib/autodarts";
    };
    groups.autodarts = { };
  };

  # Translated from the user unit the binary itself writes
  # (`autodarts service install`).
  systemd.services.autodarts = {
    description = "Autodarts board";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    # Upstream gives up after 5 starts in 60s. Never rate-limited here: on this
    # keyboardless box, a unit that gave up stays down until someone logs in.
    startLimitIntervalSec = 0;

    serviceConfig = {
      # READY=1 comes once the cameras are open and the API is bound. Bare
      # `autodarts` only prints help, so without `run` the start fails.
      Type = "notify";
      NotifyAccess = "main";
      ExecStart = "${lib.getExe autodarts} run";
      Restart = "always";
      RestartSec = 5;
      # A wedged uvcvideo can block V4L2's close() in the kernel.
      TimeoutStopSec = 15;
      WatchdogSec = 30;

      User = "autodarts";
      Group = "autodarts";
      StateDirectory = "autodarts";
      StateDirectoryMode = "0700";
      UMask = "0077";

      # Cameras only, including ones plugged in later.
      DevicePolicy = "closed";
      DeviceAllow = [ "char-video4linux rw" ];

      NoNewPrivileges = true;
      CapabilityBoundingSet = "";
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      ProtectControlGroups = true;
      ProtectClock = true;
      ProtectHostname = true;
      RestrictNamespaces = true;
      RestrictRealtime = true;
      LockPersonality = true;
      SystemCallArchitectures = "native";
      # AF_NETLINK: its mDNS advertiser enumerates the interfaces.
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        "AF_UNIX"
        "AF_NETLINK"
      ];
    };
  };
}
