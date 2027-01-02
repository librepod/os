# Borgmatic backup module with FluxCD integration
#
# This module configures borgmatic for automated nightly backups of k3s PVC data.
# All PVCs are backed up by default; label a PVC or its Namespace
# `backup.libre.pod/disabled=true` to skip.
# Borg's content-addressed storage enables per-PVC restore via path-based extraction
# without requiring separate backup jobs per PVC.
#
# Pre/post backup hooks suspend/resume HelmReleases and FluxCD Kustomizations,
# then scale K8s deployments for consistent snapshots.
# The hooks use borgmatic's `commands` system (not deprecated before_backup/after_backup).
#
# Post-backup order (all three are required):
#   1. Resume HelmReleases (remove suspend flag set by pre-backup)
#   2. Restore scaled-down deployments (Helm's three-way merge won't do it)
#   3. Resume Kustomizations (Jobs find healthy services)
#
# Helm's three-way strategic merge preserves externally-scaled replicas on
# upgrade, so the pre-backup script saves replica counts to a state file and
# the post-backup script restores them explicitly. See post-backup.sh for the
# full SSA field-ownership explanation. The state file lives under /var/lib
# (persistent): if a reboot interrupts the backup window, suspend flags in
# etcd and replicas=0 survive while /run does not — borgmatic-recovery.service
# reruns post-backup at boot while the state file exists (issue #12).
#
# Dynamic source directories:
#   A generate-sources script queries k8s for the PVCs to back up (see
#   modules/common/backup-hooks/scripts/backup-pvcs.jq, shared with
#   pre-backup), resolves their NFS paths via the bound PV's spec.nfs.path,
#   and writes them to /run/borgmatic/sources.yaml.
#   The base borgmatic config includes this file via <<: !include (deep merge).
#   Because pkgs.formats.yaml cannot produce the custom <<: !include YAML tag,
#   we use runCommand to prepend it to the generated config.
#
# To skip a PVC from backup:
#   kubectl label pvc <pvc-name> -n <namespace> backup.libre.pod/disabled=true
#
# To skip every PVC in a namespace (e.g. PVCs a controller creates at runtime):
#   kubectl label ns <namespace> backup.libre.pod/disabled=true
#
# To restore a specific PVC:
#   borgmatic extract --archive latest --restore-path exports/k3s/<namespace>/<pvc-name>/

{
  config,
  pkgs,
  lib,
  ...
}:

let
  # modules/backup-disk points this at the backup disk; library devices keep a
  # USB drive, automounted by modules/common/usb-automount.nix.
  repoPath = config.librepod.borgmatic.repoPath;
  mountPoint = dirOf repoPath;

  # Shared pre/post-backup hooks + boot recovery unit (issue #12), built for
  # this tool by modules/common/backup-hooks.
  backupHooks = import ../common/backup-hooks {
    inherit pkgs;
    toolName = "borgmatic";
    stateFilePath = "/var/lib/borgmatic/scaled-deployments.txt";
    backupUnitName = "borgmatic.service";
  };

  ensureRepoScript = pkgs.writeShellApplication {
    name = "borgmatic-ensure-repo";
    runtimeInputs = with pkgs; [
      borgbackup
      util-linux
    ];
    text = ''
      # Soft fail if the backup drive isn't mounted (exit 75 = skip this repo gracefully)
      if ! findmnt '${mountPoint}' > /dev/null; then
        echo 'LOG:INFO Backup drive not mounted, skipping (soft failure)'
        exit 75
      fi

      # Auto-initialize the borg repository on first run
      if [ ! -f '${repoPath}/config' ]; then
        echo 'LOG:INFO Initializing borg repository at ${repoPath}'
        borg init --encryption=none '${repoPath}'
      fi
    '';
  };

  generateSourcesScript = pkgs.writeShellApplication {
    name = "borgmatic-generate-sources";
    runtimeInputs = with pkgs; [
      k3s
      jq
      coreutils
    ];
    text = "PVC_FILTER=${backupHooks.pvcFilter}\n" + builtins.readFile ./scripts/generate-sources.sh;
  };

  inherit (backupHooks)
    preBackupScript
    postBackupScript
    ;

  # Generate structured borgmatic config, then prepend the <<: !include directive.
  # pkgs.formats.yaml cannot produce custom YAML tags (like !include) or unquoted
  # merge keys (<<), so we concatenate: raw include line + generated YAML body.
  borgmaticConfig =
    let
      rawConfig = (pkgs.formats.yaml { }).generate "borgmatic-raw.yaml" {
        repositories = [
          {
            path = repoPath;
            label = "local";
          }
        ];
        compression = "zstd,3";
        keep_daily = 7;
        keep_weekly = 4;
        keep_monthly = 12;
        commands = [
          {
            before = "repository";
            run = [ "${ensureRepoScript}/bin/borgmatic-ensure-repo" ];
          }
          {
            before = "configuration";
            when = [ "create" ];
            run = [ "${preBackupScript}/bin/borgmatic-pre-backup" ];
          }
          # Only after an archive is written: a soft skip (no disk) exits 0 without
          # one. The updater's pre-install backup checks it (modules/image-updates).
          {
            after = "action";
            when = [ "create" ];
            states = [ "finish" ];
            run = [
              "${pkgs.coreutils}/bin/mkdir -p /var/lib/librepod/backup && ${pkgs.coreutils}/bin/touch /var/lib/librepod/backup/last-success"
            ];
          }
          {
            after = "configuration";
            when = [ "create" ];
            states = [
              "finish"
              "fail"
            ];
            run = [ "${postBackupScript}/bin/borgmatic-post-backup" ];
          }
        ];
      };
    in
    pkgs.runCommand "borgmatic-config.yaml" { } ''
      echo '<<: !include /run/borgmatic/sources.yaml' > $out
      cat ${rawConfig} >> $out
    '';
in
{
  options.librepod.borgmatic.repoPath = lib.mkOption {
    type = lib.types.str;
    default = "/media/USB DISK/borg-repo";
    description = ''
      Borg repository. Its directory must be a mount point for a run to start.
    '';
  };

  config = {
    # Make backup scripts available system-wide
    environment.systemPackages = [
      generateSourcesScript
      preBackupScript
      postBackupScript
    ];

    # Borgmatic service configuration
    services.borgmatic = {
      enable = true;
      settings = { };
    };

    # Custom borgmatic config with <<: !include for dynamic source directories.
    # Overrides the empty config generated by services.borgmatic.settings.
    environment.etc."borgmatic/config.yaml".source = lib.mkForce borgmaticConfig;

    # Override timer schedule (default from upstream package is hourly)
    systemd.timers.borgmatic.timerConfig = {
      OnCalendar = "*-*-* 03:15:00";
      Persistent = true;
    };

    # Ensure borgmatic runs after k3s is ready, and generate dynamic sources before backup.
    # Ordered after k3s, never wanting it: a run that modules/image-updates skips
    # during an install would still start the k3s the install stopped.
    systemd.services.borgmatic = {
      wants = [ "network-online.target" ];
      after = [
        "k3s.service"
        "network-online.target"
        # Pure ordering (no wants): serialize with boot recovery in case the
        # Persistent timer fires a catch-up backup while recovery is restoring.
        "borgmatic-recovery.service"
      ];
      # No disk, no run. ensure-repo's soft skip (exit 75) comes too late: the
      # pre-backup hook runs first and scales the fleet down for nothing. The
      # condition skips the whole unit without failing it: a device without a
      # backup disk sees nothing at 03:15, and an install stops at "did not run".
      # Not a [Unit] ConditionPathIsMountPoint: it takes the path raw, and the
      # USB one has a space.
      # ponytail: a mounted directory only; a remote repository needs an option.
      serviceConfig = backupHooks.stopPostConfig // {
        ExecCondition = "${pkgs.util-linux}/bin/findmnt ${lib.escapeShellArg mountPoint}";
        ExecStartPre = [
          "${pkgs.coreutils}/bin/mkdir -p /run/borgmatic"
          "${generateSourcesScript}/bin/borgmatic-generate-sources"
        ];
      };
    };

    # Boot-time recovery from a reboot during the backup window (issue #12):
    # a surviving state file means a backup was interrupted mid-run — the fleet
    # is at 0 replicas with Flux suspended. The shared recovery unit reruns
    # post-backup (guarding against a mid-backup `nixos-rebuild switch`) and
    # retries until the restore fully succeeds.
    systemd.services.borgmatic-recovery = backupHooks.recoveryService;
  };
}
