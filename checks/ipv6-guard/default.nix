# checks/ipv6-guard/default.nix — the networking module lets inbound IPv6 in
# only from link-local/ULA sources, keeps IPv4 open, and accepts router
# advertisements (Thread routes) on both backends: scripted (library devices)
# and networkd (image devices). The test VLAN gives each node a 2001:db8::
# address, which stands in for a public one.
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
      systemd.services.listener = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server 8080 --bind ::";
      };
    };
in
nixpkgs.legacyPackages.x86_64-linux.testers.runNixOSTest {
  name = "ipv6-guard";

  nodes.client = { };
  nodes.scripted = pod false;
  nodes.networkd = pod true;

  testScript = ''
    start_all()
    client.wait_for_unit("network-online.target")

    # RAs accepted even once forwarding is on (future Cilium with IPv6)
    assert scripted.succeed("cat /proc/sys/net/ipv6/conf/eth1/accept_ra").strip() == "2"
    assert scripted.succeed("cat /proc/sys/net/ipv6/conf/eth1/accept_ra_rt_info_max_plen").strip() == "64"
    networkd.succeed("grep -qx 'IPv6AcceptRA=true' /etc/systemd/network/40-eth1.network")

    for pod in (scripted, networkd):
        pod.wait_for_unit("listener.service")
        pod.wait_for_open_port(8080)
        pod.succeed("nft list table ip6 librepod-lan-only")

        addr = lambda args: pod.succeed(f"ip -o {args} dev eth1 | awk '{{print $4}}' | cut -d/ -f1 | head -1").strip()
        ll, gua, v4 = addr("-6 addr show scope link"), addr("-6 addr show scope global"), addr("-4 addr show")

        client.succeed(f"curl -sf --max-time 5 'http://[{ll}%eth1]:8080/'")  # link-local: LAN
        client.succeed(f"curl -sf --max-time 5 http://{v4}:8080/")             # IPv4 untouched
        client.fail(f"curl -sf --max-time 5 'http://[{gua}]:8080/'")           # public source: dropped
        client.succeed(f"ping -6 -c1 -W5 {gua}")                               # ICMPv6 still passes
  '';
}
