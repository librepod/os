# modules/backup-disk — an image device's backups live on its backup disk, found
# by the partition UUID on root; the disk's format is listed in modules/identity.
# Without the disk the device still boots: borgmatic's unit waits for the mount.
{
  pkgs,
  lib,
  config,
  ...
}:
let
  mountPoint = "/mnt/backup";
in
{
  # Another LibrePod's backup disk carries the same label: match the recorded UUID.
  services.udev.extraRules = ''
    SUBSYSTEM=="block", ENV{ID_PART_ENTRY_NAME}=="librepod-backup", PROGRAM="${pkgs.gnugrep}/bin/grep -qxF $env{ID_PART_ENTRY_UUID} /etc/librepod/backup-partuuid", SYMLINK+="disk/librepod-backup"
  '';
  fileSystems.${mountPoint} = {
    device = "/dev/disk/librepod-backup";
    fsType = "ext4";
    options = [ "nofail" ];
  };
  # The repository sits on that disk; its directory is what borgmatic waits for.
  librepod.borgmatic.repoPath = lib.mkIf config.services.borgmatic.enable (
    lib.mkDefault "${mountPoint}/borg-repo"
  );
}
