# checks/ipv6-guard/default.nix — the networking module lets new inbound IPv6
# in only from the LAN (link-local, ULA, or the host's own /64), keeps IPv4
# open, and learns a Thread route and a ULA address from router advertisements,
# on both backends: scripted (library devices) and networkd (image devices).
# The client is the LAN router: radvd advertises a ULA prefix, a Thread-style
# route (RIO) and a DNS server. Its 2001:db8:99::1 stands in for an internet
# host, fd11:22::1 for a Thread device behind the border router.
# Run locally (KVM): nix build .#ipv6-guard -L
{ nixpkgs }:
let
  pod =
    useNetworkd:
    { pkgs, ... }:
    {
      imports = [ ../../modules/networking ];
      networking.hostName = if useNetworkd then "networkd" else "scripted";
      networking.useNetworkd = useNetworkd;
      environment.systemPackages = [ pkgs.nftables ];
      systemd.services.listener = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server 8080 --bind ::";
      };
    };
in
nixpkgs.legacyPackages.x86_64-linux.testers.runNixOSTest {
  name = "ipv6-guard";

  nodes.client = {
    boot.kernel.sysctl."net.ipv6.conf.all.forwarding" = 1;
    services.radvd = {
      enable = true;
      config = ''
        interface eth1 {
          AdvSendAdvert on;
          MinRtrAdvInterval 3;
          MaxRtrAdvInterval 10;
          prefix fd00:1::/64 { };
          route fd11:22::/64 { };
          RDNSS fd00:1::53 { };
        };
      '';
    };
  };
  nodes.scripted = pod false;
  nodes.networkd = pod true;

  testScript = ''
    start_all()
    client.wait_for_unit("radvd.service")
    client.succeed("ip -6 addr add fd11:22::1/128 dev eth1 nodad")
    client.succeed("ip -6 addr add 2001:db8:99::1/128 dev eth1 nodad")

    for pod in (scripted, networkd):
        pod.wait_for_unit("listener.service")
        pod.wait_for_open_port(8080)
        pod.succeed("nft list table ip6 librepod-lan-only")

        # From the RAs: the Thread route (RIO) and a ULA address
        pod.wait_until_succeeds("ip -6 route show fd11:22::/64 | grep -q via", timeout=60)
        pod.wait_until_succeeds("ip -6 addr show dev eth1 to fd00:1::/64 | grep -q inet6", timeout=60)

        addr = lambda args: pod.succeed(f"ip -o {args} dev eth1 | awk '{{print $4}}' | cut -d/ -f1 | head -1").strip()
        ll, v4, gua = addr("-6 addr show scope link"), addr("-4 addr show"), addr("-6 addr show to 2001:db8:1::/64")

        curl = "curl -sf --max-time 5"
        client.succeed(f"{curl} 'http://[{ll}%eth1]:8080/'")                     # link-local
        client.succeed(f"{curl} http://{v4}:8080/")                              # IPv4 untouched
        client.succeed(f"{curl} 'http://[{gua}]:8080/'")                         # same /64: LAN
        client.succeed(f"{curl} --interface fd11:22::1 'http://[{gua}]:8080/'")  # Thread device, answered over the RIO route
        client.fail(f"{curl} --interface 2001:db8:99::1 'http://[{gua}]:8080/'") # internet: dropped
        client.succeed(f"ping -6 -c1 -W5 -I 2001:db8:99::1 {gua}")               # ICMPv6 still passes

    # Scripted: the LAN NIC takes RAs even with forwarding on, links made later don't
    assert scripted.succeed("cat /proc/sys/net/ipv6/conf/eth1/accept_ra").strip() == "2"
    assert scripted.succeed("cat /proc/sys/net/ipv6/conf/eth1/accept_ra_rt_info_max_plen").strip() == "64"
    scripted.succeed("ip link add dummy0 type dummy")
    assert scripted.succeed("cat /proc/sys/net/ipv6/conf/dummy0/accept_ra").strip() == "0"

    # networkd: the RA's DNS server is not used (k3s would swap the host's for 8.8.8.8)
    networkd.succeed("networkctl status eth1 | grep -q fd00:1::")
    networkd.fail("networkctl status eth1 | grep -qw fd00:1::53")
  '';
}
