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
        "obfs4 90.214.114.237:51121 86BDA202CAAD3865220C79DC564BFE07727D27F5 cert=VvivTvsAqUlCKDp30rpNHf5lU0eEwquwPoVCWRHTh68u9FyWPJHC0ufo4WUIHMqGkdLfUA iat-mode=0"
        "obfs4 194.38.20.23:1488 BCB509B8E75CB90404A5B7641D53C11A63EC1C4B cert=x1SX64z2FRZgVN+npM2ce/z+GuzhMpLyhCDObIFpwCWdK1eRVzVnnnmZxQOy6dMMnGe4eQ iat-mode=0"
        "obfs4 167.235.78.36:40678 C8C01639C3333ED20799C69B149641A6568044BC cert=PWxWCoFmK8B+x8WYbgWmTjfXsmRFjL3P5ptPdvzqks7nzMLroLlXc+wG49hpBlF3UG20bA iat-mode=0"
        "obfs4 159.69.155.42:64255 99435AEB7614FCB425EF565856229E2E27A175F3 cert=Js2tgdMZvXSk2ogkWi+Mdtvi3LMX/6jv5MMqT7UVOdVklVfeGx7NXXwDeheFu1H5ORN6Zw iat-mode=0"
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