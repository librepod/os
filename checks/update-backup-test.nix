# checks/update-backup-test.nix — NixOS VM test: the update owns the backup.
# The real updater units and borgmatic's unit, with the backup itself a stand-in
# that holds on a file, k3s a stand-in, and a sysupdate stub that offers 0.5.1
# and fails its write, so an install ends in abort_install and the VM never
# reboots. An install waits for a backup that is already running and stops k3s
# only after it; a backup started while an install is in flight is skipped and
# leaves k3s stopped; the timer's Persistent catch-up during a new version's
# health gate is skipped; a failed backup aborts the install, reason in status,
# and so does a backup that exits 0 without writing an archive.
{ pkgs }:

let
  # Logs its start and end; holds while hold-backup exists, fails while backup-fails does.
  # On success it stamps as modules/borgmatic's hook does, unless no-archive exists
  # (borgmatic's soft skip: exit 0, no archive).
  fakeBackup = pkgs.writeShellScript "fake-backup" ''
    echo backup-start >> /run/test/order
    while [ -e /run/test/hold-backup ]; do sleep 0.2; done
    echo backup-end >> /run/test/order
    [ ! -e /run/test/backup-fails ] || exit 1
    [ -e /run/test/no-archive ] || { mkdir -p /var/lib/librepod/backup && touch /var/lib/librepod/backup/last-success; }
  '';
in
pkgs.testers.runNixOSTest {
  name = "update-backup";

  nodes.machine =
    { lib, pkgs, ... }:
    {
      imports = [
        ../modules/image-updates
        ../modules/borgmatic
      ];
      # What modules/image gives the updater.
      options.librepod.image.healthCheck = lib.mkOption { type = lib.types.str; };

      config = {
        system.image.version = "0.5.0";
        system.build.sysupdate = pkgs.writeShellScriptBin "systemd-sysupdate" ''
          case " $* " in
            *" list 0.5.1 "*) echo '{"version":"0.5.1","available":true}' ;;
            *" list "*) echo '{"all":["0.5.1"]}' ;;
            *" update "*) exit 1 ;;
          esac
        '';
        # updater.sh holds after the snapshot while this exists.
        systemd.services.librepod-update.environment.LIBREPOD_TEST_HOLD = "/run/test/hold-install";
        # Only the test starts the timers.
        systemd.timers.librepod-update.wantedBy = lib.mkForce [ ];
        systemd.timers.borgmatic = {
          wantedBy = lib.mkForce [ ];
          timerConfig.RandomizedDelaySec = 0;
        };
        systemd.services.borgmatic.serviceConfig = {
          ExecStartPre = lib.mkForce [ "" ]; # upstream's 1 min sleep and the module's PVC list
          ExecStart = [
            ""
            "${fakeBackup}"
          ];
        };
        # k3s as far as the updater and borgmatic can tell.
        systemd.services.k3s = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
            ExecStopPost = "${pkgs.runtimeShell} -c 'echo k3s-stop >> /run/test/order'";
          };
        };
        virtualisation.emptyDiskImages = [ 16 ]; # the backup disk
      };
    };

  testScript = ''
    import json

    S = "/var/lib/librepod/updates"

    def status() -> dict:
        return json.loads(machine.succeed(f"cat {S}/status.json"))

    def order() -> list[str]:
        return machine.succeed("cat /run/test/order").split()

    def wait_detail(text: str) -> None:
        machine.wait_until_succeeds(f"grep -qF '{text}' {S}/status.json")

    machine.wait_for_unit("k3s.service")
    machine.succeed(
        "mkdir -p /run/test /etc/librepod && touch /run/test/order",
        # the backup disk: one GPT partition, recorded on root as the installer does
        "printf 'label: gpt\\n,\\n' | sfdisk /dev/vdb && udevadm settle",
        "lsblk -no PARTUUID /dev/vdb1 > /etc/librepod/backup-partuuid",
        "test -e /dev/disk/by-partuuid/$(cat /etc/librepod/backup-partuuid)",
    )

    with subtest("no backup disk mounted: the run is skipped before anything is backed up"):
        machine.succeed("systemctl start borgmatic.service")  # what the timer does; returns at once
        assert order() == [], order()  # not even the pre-backup hook: nothing is scaled down
        machine.succeed("mkdir -p '/media/USB DISK' && mount -t tmpfs tmpfs '/media/USB DISK'")

    with subtest("an install waits for the backup that is running, and stops k3s only after it"):
        machine.succeed("touch /run/test/hold-backup /run/test/hold-install")
        machine.succeed("systemctl start --no-block borgmatic.service")  # as its timer does
        machine.wait_until_succeeds("grep -qx backup-start /run/test/order")
        machine.succeed("librepod-update install now")
        wait_detail("backing up before installing 0.5.1")
        machine.sleep(5)
        machine.succeed("systemctl is-active k3s.service", f"test ! -e {S}/record.json")
        machine.succeed("rm /run/test/hold-backup")
        machine.wait_for_file("/run/test/hold-install.held")
        assert order() == ["backup-start", "backup-end", "k3s-stop"], order()  # joined, not run again

    with subtest("while the install is in flight, a backup is skipped and k3s stays stopped"):
        machine.succeed("systemctl start borgmatic.service")  # what the timer does; returns once skipped
        assert order() == ["backup-start", "backup-end", "k3s-stop"], order()
        machine.fail("systemctl is-active k3s.service")
        machine.succeed("rm /run/test/hold-install")  # the write fails: abort_install starts k3s again
        wait_detail("could not install 0.5.1")
        machine.succeed("systemctl is-active k3s.service", f"test ! -e {S}/record.json")

    with subtest("the timer's catch-up during a new version's health gate is skipped"):
        # The new version's first boot: the record stays until the gate passes.
        machine.succeed(f"""echo '{{"from":"0.4.9","to":"0.5.0","phase":"installed"}}' > {S}/record.json""")
        machine.succeed(
            "mkdir -p /var/lib/systemd/timers",
            "touch -d '2 days ago' /var/lib/systemd/timers/stamp-borgmatic.timer",
            "systemctl start borgmatic.timer",  # Persistent: the run it missed fires now
        )
        # Fired (the timer's stamp is fresh) and dealt with. A skipped run leaves
        # no trace in the unit's own timestamps, so none is looked at.
        stamp = "/var/lib/systemd/timers/stamp-borgmatic.timer"
        machine.wait_until_succeeds(f"[ $(stat -c %Y {stamp}) -gt $(date -d '1 day ago' +%s) ]")
        machine.wait_until_succeeds("! systemctl list-jobs --no-legend | grep -q borgmatic.service")
        assert order().count("backup-start") == 1, order()
        # The gate passed and finish dropped the record: backups run again.
        machine.succeed("systemctl stop borgmatic.timer", f"rm {S}/record.json", "systemctl start borgmatic.service")
        assert order().count("backup-start") == 2, order()

    with subtest("a failed backup aborts the install, and the status says why"):
        # The install stopped above listed 0.5.1; a stale entry would hide one this run adds.
        machine.succeed(f"rm -f {S}/failed-versions", "touch /run/test/backup-fails", "librepod-update install now")
        wait_detail("did not install 0.5.1: the backup failed; still on 0.5.0")
        assert status()["state"] == "failed", status()
        machine.succeed("systemctl is-active k3s.service", f"test ! -e {S}/record.json")
        assert order().count("backup-start") == 3 and order().count("k3s-stop") == 1, order()
        # Not the version's fault: automatic installs try again the next night.
        machine.succeed("test -e /run/librepod-update/backup-failed")
        assert status()["failedVersions"] == [], status()

    with subtest("a backup that exits 0 without an archive aborts the install"):
        machine.succeed(
            "rm /run/test/backup-fails && touch /run/test/no-archive",
            "touch -d '1 hour ago' /var/lib/librepod/backup/last-success",  # an earlier archive's
            "librepod-update install now",
        )
        wait_detail("did not install 0.5.1: the backup did not run (is the backup disk mounted?); still on 0.5.0")
        assert status()["state"] == "failed" and status()["failedVersions"] == [], status()
        machine.succeed("systemctl is-active k3s.service", f"test ! -e {S}/record.json")
        assert order().count("backup-start") == 4 and order().count("k3s-stop") == 1, order()
  '';
}
