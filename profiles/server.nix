# Headless hosts. Adds log hygiene and drops desktop-oriented defaults.
{
  imports = [ ./base.nix ];

  services = {
    journald.settings.Journal = {
      Storage = "persistent";
      Compress = true;
      SystemMaxUse = "200M";
      SystemKeepFree = "50M";
      RateLimitIntervalSec = "30s";
      RateLimitBurst = 1000;
      ForwardToSyslog = false;
    };

    logrotate.enable = true;

    printing.enable = false;
  };

  systemd.coredump.enable = false;
}
