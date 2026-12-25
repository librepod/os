{
  config,
  lib,
  pkgs,
  ...
}:

let
  # policy drop: a new inbound IPv6 connection is let in only from link-local
  # (fe80::/10) or ULA (fc00::/7, which includes Thread's fd… prefixes).
  # Replies to outbound traffic and ICMPv6 (neighbor discovery and router
  # advertisements need it) still pass. IPv4 is untouched.
  # Future Cilium with IPv6 pods: pod-to-host traffic comes from the pod CIDR,
  # so pick a ULA pod CIDR (it passes this table) or add that CIDR here.
  lanOnlyIPv6 = pkgs.writeText "librepod-lan-only-ipv6.nft" ''
    table ip6 librepod-lan-only
    delete table ip6 librepod-lan-only
    table ip6 librepod-lan-only {
      chain input {
        type filter hook input priority filter; policy drop;
        ct state established,related accept
        iifname "lo" accept
        meta l4proto ipv6-icmp accept
        ip6 saddr { fe80::/10, fc00::/7 } accept
      }
    }
  '';
in
{
  # IPv6 is on for Matter over Thread (Home Assistant): the host needs the
  # Thread network's route and a ULA address, both from router advertisements.
  # It may then also get a public address from the ISP router, and the firewall
  # is off, so the librepod-lan-only nftables table below keeps that address
  # unreachable from outside the LAN.
  networking = {
    enableIPv6 = true;
    # Stable addresses for an appliance; privacy addresses only add churn.
    tempAddresses = "disabled";
    hostName = lib.mkDefault "librepod";

    # The global useDHCP flag is deprecated, therefore explicitly set to false here.
    # Per-interface useDHCP will be mandatory in the future, so this generated config
    # replicates the default behaviour.
    useDHCP = lib.mkDefault false;

    # Enables DHCP on each ethernet and wireless interface. In case of scripted networking
    # (the default) this is the recommended approach. When using systemd-networkd it's
    # still possible to use this option, but it's recommended to use it in conjunction
    # with explicit per-interface declarations with `networking.interfaces.<interface>.useDHCP`.
    # useDHCP = lib.mkDefault true;
    # These needs to be applied in each machine root module i.e. ./machines/<machine>/default.nix
    # depending on the ethernet adapter name.
    # interfaces.enp1s0.useDHCP = lib.mkDefault true;
    # interfaces.wlp2s0.useDHCP = lib.mkDefault true;

    # TODO: Enable firewall and configure it properly
    firewall.enable = lib.mkDefault false;
  };

  # Router advertisements carry the Thread network's route (a Route Information
  # Option, RIO) and the ULA prefix. Who handles them depends on the backend:
  # image devices get networkd (nixpkgs' image-based-appliance profile), library
  # devices scripted networking with dhcpcd.
  #
  # Both backends, with future Cilium in mind: Cilium with IPv6 enabled turns
  # net.ipv6.conf.all.forwarding on, and by default RAs are then ignored, losing
  # the Thread route and ULA address silently. So RAs are accepted explicitly.

  # networkd handles RAs itself (RIO routes included) and sets the kernel's
  # accept_ra to 0. IPv6AcceptRA=yes keeps it on with forwarding on. Same .network
  # names as nixpkgs' networking.interfaces translation (40-<name>).
  systemd.network.networks = lib.mkIf config.networking.useNetworkd (
    lib.genAttrs (map (name: "40-${name}") (lib.attrNames config.networking.interfaces)) (_: {
      networkConfig.IPv6AcceptRA = true;
    })
  );

  # Scripted networking: the kernel handles RAs, since dhcpcd would do SLAAC and
  # DHCPv6 itself and skip RIO routes. Per physical NIC, from udev (coldplug
  # included), as nixpkgs does for use_tempaddr: sysctl.d's `default` keys miss
  # NICs that exist before systemd-sysctl runs. Virtual links (veth, cni0,
  # flannel, cilium_*, lxc*) are left alone, so a pod can't feed the host RAs.
  # - accept_ra=2: take RAs even with forwarding on (1 would drop them).
  # - accept_ra_rt_info_max_plen=64: learn the Thread /64 route from the border
  #   router's RIO (0, the kernel default, ignores them).
  networking.dhcpcd.extraConfig = "noipv6";
  services.udev.extraRules = lib.mkIf (!config.networking.useNetworkd) ''
    ACTION=="add", SUBSYSTEM=="net", DEVPATH!="/devices/virtual/*", RUN+="${pkgs.bash}/bin/sh -c 'echo 2 > /proc/sys/net/ipv6/conf/$name/accept_ra; echo 64 > /proc/sys/net/ipv6/conf/$name/accept_ra_rt_info_max_plen'"
  '';

  # A table of its own, loaded by nft directly, not networking.nftables: that
  # module can flush the whole ruleset on reload, which would wipe the
  # iptables-nft rules k3s/flannel (and Cilium's CILIUM_* chains) keep there.
  # Ordered like nixpkgs' firewall: up before any interface gets an address.
  # Future Cilium: keep its host firewall (hostFirewall.enabled) off while this
  # table guards the host, or move these rules into a Cilium host policy and
  # drop this unit; two host firewalls are two places to debug.
  systemd.services.librepod-lan-only-ipv6 = {
    description = "Drop inbound IPv6 from outside the LAN";
    wantedBy = [ "sysinit.target" ];
    wants = [ "network-pre.target" ];
    before = [ "network-pre.target" ];
    unitConfig.DefaultDependencies = false;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.nftables}/bin/nft -f ${lanOnlyIPv6}";
      ExecStop = "${pkgs.nftables}/bin/nft delete table ip6 librepod-lan-only";
    };
  };

  # mDNS: every appliance answers at <hostname>.local on the LAN
  # (librepod-dev.local, librepod-m90q.local, ...). Per-device names only:
  # a shared "librepod" alias would collide once two devices share a LAN —
  # mDNS conflict resolution makes the winner nondeterministic.
  services.avahi = {
    enable = lib.mkDefault true;
    nssmdns4 = true;
    # IPv4 only: with IPv6 on, avahi would publish fe80:: AAAA records that
    # Linux clients get without a scope id, and no service listens on IPv6.
    ipv6 = false;
    openFirewall = true;
    # Publish only the declared interface(s) — hw profiles declare exactly the
    # LAN NIC. Without this, avahi also answers with cluster-internal
    # addresses (cni0 10.42.x.x, flannel), which LAN clients can't use.
    # An empty attrset falls back to avahi's "all interfaces" default.
    allowInterfaces = lib.mkDefault (lib.attrNames config.networking.interfaces);
    publish = {
      enable = true;
      addresses = true;
    };
  };
  # avahi is the only mDNS responder: a second one (resolved, on with networkd)
  # makes <hostname>.local unreliable. Inert where resolved is off.
  services.resolved.settings.Resolve.MulticastDNS = false;
}
