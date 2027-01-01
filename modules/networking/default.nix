{
  config,
  lib,
  pkgs,
  ...
}:

let
  # policy drop: a new inbound IPv6 connection is let in only from the LAN:
  # link-local (fe80::/10), ULA (fc00::/7, which includes Thread's fd… prefixes),
  # or a /64 this host has an address in (LAN devices on the ISP prefix, e.g.
  # Matter over Wi-Fi). Replies to outbound traffic and ICMPv6 (neighbor
  # discovery and router advertisements need it) still pass. IPv4 is untouched.
  # Future Cilium with IPv6 pods: pod-to-host traffic comes from the pod CIDR,
  # so pick a ULA pod CIDR (it passes this table) or add that CIDR here.
  lanOnlyIPv6 = pkgs.writeText "librepod-lan-only-ipv6.nft" ''
    table ip6 librepod-lan-only
    delete table ip6 librepod-lan-only
    table ip6 librepod-lan-only {
      # The host's own /64s: every inbound packet's destination is in one.
      # The timeout drops a prefix the ISP has taken back.
      set own64 {
        type ipv6_addr
        flags dynamic, timeout
        timeout 1h
      }
      chain input {
        type filter hook input priority filter; policy drop;
        ct state established,related accept
        iifname "lo" accept
        meta l4proto ipv6-icmp accept
        ip6 saddr { fe80::/10, fc00::/7 } accept
        update @own64 { ip6 daddr & ffff:ffff:ffff:ffff:: }
        ip6 saddr & ffff:ffff:ffff:ffff:: @own64 accept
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
    enableIPv6 = lib.mkDefault true;
    # Stable addresses for an appliance; privacy addresses only add churn.
    tempAddresses = lib.mkDefault "disabled";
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
    lib.mapAttrs' (
      _: i:
      lib.nameValuePair "40-${i.name}" {
        networkConfig.IPv6AcceptRA = true;
        # Online means IPv4: k3s picks its node IP when it starts, and with only
        # an RA's default route it would pick IPv6 and clash with the IPv4 cluster.
        linkConfig.RequiredFamilyForOnline = "ipv4";
        # DNS stays IPv4: a link-local DNS server (common in RAs) makes k3s drop
        # the host resolv.conf and send every pod to 8.8.8.8.
        ipv6AcceptRAConfig.UseDNS = false;
        dhcpV6Config.UseDNS = false;
      }
    ) config.networking.interfaces
  );

  # Scripted networking: the kernel handles RAs, since dhcpcd would do SLAAC and
  # DHCPv6 itself and skip RIO routes. IPv6rs = false keeps nixpkgs from writing
  # per-interface `interface X` blocks ahead of extraConfig, which would scope
  # noipv6 to the last of them.
  networking.dhcpcd.IPv6rs = false;
  networking.dhcpcd.extraConfig = lib.mkBefore "noipv6";
  # Per declared interface (hw profiles declare the LAN NIC), as sysctl.d keys:
  # systemd-sysctl applies them at boot, on each switch, and from udev when the
  # NIC appears.
  # - accept_ra=2: take RAs even with forwarding on (1 would drop them).
  # - accept_ra_rt_info_max_plen=64: learn the Thread /64 route from the border
  #   router's RIO (0, the kernel default, ignores them).
  boot.kernel.sysctl = {
    # Links created later (veth, cni0, flannel, cilium_*, lxc*) take no RAs, so a
    # pod can't feed the host routes.
    "net.ipv6.conf.default.accept_ra" = 0;
  }
  // lib.optionalAttrs (!config.networking.useNetworkd) (
    lib.concatMapAttrs (
      _: i:
      let
        conf = "net.ipv6.conf.${lib.replaceStrings [ "." ] [ "/" ] i.name}";
      in
      {
        "${conf}.accept_ra" = 2;
        "${conf}.accept_ra_rt_info_max_plen" = 64;
      }
    ) config.networking.interfaces
  );

  # A table of its own, loaded by nft directly, not networking.nftables: that
  # module blacklists the ip_tables kernel module, and with a ruleset set it
  # flushes the whole ruleset on reload, wiping the iptables rules k3s/flannel
  # (and Cilium's CILIUM_* chains) keep there.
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
    # A switch reloads instead of restarting: the ruleset replaces the table in
    # one transaction. No ExecStop: stopping must not leave IPv6 unfiltered.
    reloadIfChanged = true;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.nftables}/bin/nft -f ${lanOnlyIPv6}";
      ExecReload = "${pkgs.nftables}/bin/nft -f ${lanOnlyIPv6}";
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
    ipv6 = lib.mkDefault false;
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
