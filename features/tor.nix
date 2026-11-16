#  features/tor.nix
{ pkgs, lib, ... }:
{
  services.tor = {
      enable = true;
      torsocks.server = "127.0.0.1:9050";

    client = {
      enable = true;
      # socksListenAddress = "127.0.0.1:9050";
      # dnsListenAddress   = "127.0.0.1:9053";
    };

    settings = {
      UseBridges = true;

      ClientTransportPlugin = "obfs4 exec ${pkgs.obfs4}/bin/lyrebird";

      Bridge = [
        "obfs4 78.47.87.181:50002 F7DEC7B4350D6FB8114031B643E9CBBCC314614D cert=H7fxdvV9zeO8uQs88/foxtpYdPC+Q9TnINdGQTcxueiXIUwK1JHyc2kYhvldvpK+PZHCFQ iat-mode=0"
        "obfs4 217.142.185.126:443 FE13F04526991396B68D83680B9189E6C060EDD2 cert=twikzZtfOH0S/0ABDaMHUcEVfTcQED4NkUoECO/o2zaDL3iMN8aJDeWBzsyhrkXojRbQKg iat-mode=0"
        "obfs4 57.129.117.251:61919 85F9547D13078145C9D894AFB981BA6E4B880B61 cert=TZc+BzJg7PNIxRt0uXt3aYVmALDwV3y0UeYAioxrPfjS3Fz9lE5oTOzoX2ShaCxVtuA+UQ iat-mode=0"
        "obfs4 51.83.255.169:11012 3AA71AC0F7BACC7D6D9DEC2266630BEDF3119A25 cert=FY2BsGfP9+o69zfF3CKawbFnaNRJOtvkoe3SWIrXhTQZCovQ9Vglf4jmLwhyLfaWB+adLQ iat-mode=0"
      ];

      # AutomapHostsOnResolve = true;
      # VirtualAddrNetworkIPv4 = "10.192.0.0/10";

      # ControlPort = 9051;
      # CookieAuthentication = true;
    };
  };

  systemd.services.tor.wantedBy = lib.mkForce [];

  environment.systemPackages = with pkgs; [
    tor # обход блокирвок
    torsocks  # прокидывание трафика через tor
    obfs4
    tor-browser
  ];
}