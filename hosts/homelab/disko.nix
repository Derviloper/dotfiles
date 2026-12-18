{
  disko.devices.disk.main = {
    # By ID: the USB HDD with the InfluxDB data can enumerate as sda too.
    device = "/dev/disk/by-id/ata-512GB_SSD_MQ37W57902964";
    type = "disk";
    content = {
      type = "gpt";
      partitions = {
        ESP = {
          size = "512M";
          type = "EF00";
          content = {
            type = "filesystem";
            format = "vfat";
            mountpoint = "/boot";
            mountOptions = [ "umask=0077" ];
          };
        };
        root = {
          size = "100%";
          content = {
            type = "filesystem";
            format = "ext4";
            mountpoint = "/";
          };
        };
      };
    };
  };
}
