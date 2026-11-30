{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.scale-network.massflash;

  # Address of this station on the flashing vlan (flash0.503), as seen by
  # the APs
  stationIP = "192.168.252.1";

  # Juniper switches get a /24 of their own on the same vlan, with the
  # station as their gateway, resolver and ZTP server.
  ztpNet = "192.168.251";
  ztpStationIP = "${ztpNet}.1";

  # Upstream server holding the JunOS images, the loader script and the CGI
  # that hands each switch its config.
  ztpUpstream = "scale-ztpserver.delong.com";
  ztpLoader = "/images/switch_initial_loader.sh";

  # Switch models that get Zero Touch Provisioning. `vendor` is matched
  # against the start of DHCP option 60 and `image` is fetched from
  # ${ztpUpstream}/images/ through the nginx cache below.
  ztpModels = [
    {
      name = "ex2300-c-series";
      vendor = "Juniper-ex2300-c";
      image = "junos-arm-32-25.2R1.9.tgz";
    }
    {
      name = "ex4300-series";
      vendor = "Juniper-ex4300";
      image = "jinstall-ex-4300-21.4R3.15-signed.tgz";
    }
  ];

  ztpImageRegex = lib.concatMapStringsSep "|" (model: lib.escapeRegex model.image) ztpModels;

  # Kea expression matching clients whose option 60 starts with `prefix`
  vendorTest =
    prefix:
    let
      len = toString (builtins.stringLength prefix);
    in
    "substring(option[60].text,0,${len}) == '${prefix}'";

  # Suboptions of DHCP option 43 as understood by JunOS ZTP, see
  # switch-configuration/examples_and_references/ztp-dhcp-configuration.md
  ztpSubOptionCodes = {
    image-file-name = 0;
    config-file-name = 1;
    image-file-type = 2;
    transfer-mode = 3;
    alt-image-file-name = 4;
    http-port = 5;
    ftp-timeout = 7;
    proxyv4-info = 8;
  };

  mkZtpOptionDef = name: code: {
    inherit name code;
    space = "Juniper-ZTP";
    type = "string";
  };

  # Option 43 is what carries the suboptions to the switch
  vendorOptionDef = {
    name = "vendor-encapsulated-options";
    code = 43;
    type = "empty";
    encapsulate = "Juniper-ZTP";
  };

  keaOptionDefs = [ vendorOptionDef ] ++ lib.mapAttrsToList mkZtpOptionDef ztpSubOptionCodes;

  ztpOption = name: data: {
    inherit name data;
    space = "Juniper-ZTP";
  };

  mkModelClass = model: {
    inherit (model) name;
    test = vendorTest model.vendor;
    option-data = [
      { name = "vendor-encapsulated-options"; }
      (ztpOption "config-file-name" ztpLoader)
      (ztpOption "transfer-mode" "http")
      (ztpOption "http-port" "80")
      (ztpOption "image-file-name" "/images/${model.image}")
    ];
  };

  # Order matters: a class can only reference classes defined before it.
  keaClientClasses = lib.flatten [
    # Every Juniper EX switch lands in the switch subnet, which gives it
    # internet access and keeps it away from the massflash hook, whether or
    # not we have ZTP settings for the model.
    {
      name = "Juniper-EX-Series";
      test = vendorTest "Juniper-ex";
    }
    (map mkModelClass ztpModels)
    # Only the models above are told to provision themselves, and to do so
    # through the nginx on this station.
    {
      name = "juniper-ztp";
      test = lib.concatMapStringsSep " or " (model: "member('${model.name}')") ztpModels;
      option-data = [
        {
          name = "tftp-server-name";
          data = ztpStationIP;
        }
        {
          name = "boot-file-name";
          data = ztpLoader;
        }
        {
          name = "log-servers";
          data = "192.159.10.2";
        }
        {
          name = "ntp-servers";
          data = "209.205.228.50";
        }
      ];
    }
    {
      name = "massflash-default";
      test = "not member('Juniper-EX-Series')";
    }
  ];

  # The kea hook is global and is not told the vendor class, so go by the
  # subnet the lease came from: switches are never handed to massflash.
  massflashHook = pkgs.writeShellScript "massflash-hook" ''
    case "''${LEASE4_ADDRESS:-}" in
      ${ztpNet}.*) exit 0 ;;
    esac
    exec ${pkgs.scale-network.massflash}/bin/massflash "$@"
  '';

  addtobr = pkgs.writeShellScriptBin "addtobr" ''
    [ -z "$1" ] && echo "Usage: addtobr <network device> [untagged]" && exit 1
    ip link set "$1" master br0
    if [ "''${2:-}" = "untagged" ]; then
      # Factory default switches do ZTP untagged, the APs tag vlan 503 themselves
      bridge vlan del dev "$1" vid 1 || true
      bridge vlan add dev "$1" vid 503 pvid untagged
    else
      bridge vlan add dev "$1" vid 503
    fi
    ip link set "$1" up
  '';
in
{
  options.scale-network.massflash.enable = lib.mkEnableOption "massflash";

  config = lib.mkIf cfg.enable {
    systemd.network = {
      enable = true;

      # "Online" is an ill-defined term: <https://systemd.io/NETWORK_ONLINE/>.
      wait-online.enable = false;

      netdevs = {
        br0 = {
          netdevConfig = {
            Kind = "bridge";
            Name = "br0";
          };
          bridgeConfig.VLANFiltering = true;
        };

        flash = {
          netdevConfig = {
            Kind = "veth";
            Name = "flash0";
          };
          peerConfig = {
            Name = "flash1";
          };
        };
        flash503 = {
          vlanConfig = {
            Id = 503;
          };
          netdevConfig = {
            Kind = "vlan";
            Name = "flash0.503";
          };
        };
      };
      # Nice example: https://github.com/NixOS/nixpkgs/issues/16230#issuecomment-272331072
      networks = {
        "10-wlan" = {
          matchConfig.Type = "wlan";
          networkConfig.DHCP = "yes";
        };

        br0 = {
          matchConfig.Name = "br0";
        };

        flash0 = {
          matchConfig.Name = "flash0";
          networkConfig.VLAN = "flash0.503";
        };

        flash503 = {
          matchConfig.Name = "flash0.503";
          networkConfig.Address = [
            "${stationIP}/22"
            "${ztpStationIP}/24"
          ];
        };

        flash1 = {
          matchConfig.Name = "flash1";
          networkConfig.Bridge = "br0";
          bridgeVLANs = [ { VLAN = 503; } ];
        };
      };
    };
    networking = {
      networkmanager.enable = lib.mkForce false;
      useDHCP = false;
      # Make sure that dhcpcd doesnt timeout when interfaces are down
      # ref: https://nixos.org/manual/nixos/stable/options.html#opt-networking.dhcpcd.wait
      dhcpcd.wait = "background";

      # Assuming wifi device name
      # TODO: fix to make agnositic like flash0
      wireless = {
        enable = true;
        userControlled.enable = true;
        allowAuxiliaryImperativeNetworks = true;
      };

      # Switches doing ZTP fetch their image and config themselves, so give
      # their subnet a way out through whichever uplink is up.
      nat = {
        enable = true;
        internalIPs = [ "${ztpNet}.0/24" ];
      };
      nftables.enable = true;
      firewall = {
        # Only what nat allows gets routed, nothing on the uplink can reach
        # the flashing vlan.
        filterForward = true;
        # dns (resolved) and http (nginx) for the switches. kea uses a raw
        # socket and needs no rule.
        extraInputRules = ''
          iifname "flash0.503" tcp dport { 53, 80 } accept
          iifname "flash0.503" udp dport 53 accept
        '';
      };
    };

    # root user doesnt need credentials for massflash liveCD
    users.extraUsers.root.password = lib.mkForce "";

    # we set the hashedPassword in _common so just ensure that this is actually null
    users.extraUsers.root.hashedPassword = lib.mkForce null;

    security.sudo.wheelNeedsPassword = false;

    environment = {
      systemPackages =
        with pkgs;
        [
          expect
          git
          kea
          scale-network.massflash
          scale-network.massflash-generate-persist
          unixtools.ping
          tmux
          vim
        ]
        ++ [ addtobr ];

      etc."massflash.conf" = {
        text = ''
          state_dir="/persist/massflash"
        '';
      };
    };

    # The JunOS images are the only thing nginx caches, and they live in RAM
    fileSystems."/var/cache/nginx/junos" = {
      device = "tmpfs";
      fsType = "tmpfs";
      options = [
        "size=2G"
        "mode=0700"
        "nosuid"
        "nodev"
        "noexec"
        "uid=${toString config.users.users.nginx.uid}"
        "gid=${toString config.users.groups.nginx.gid}"
      ];
    };

    systemd.services.nginx.unitConfig.RequiresMountsFor = "/var/cache/nginx/junos";

    services = {
      openssh = {
        enable = true;
      };

      # Let the switches use this station as their resolver
      resolved.settings.Resolve.DNSStubListenerExtra = ztpStationIP;

      # Pull through cache in front of the upstream ZTP server. Switches are
      # pointed here by the tftp-server-name kea hands them.
      nginx = {
        enable = true;

        # The uplink comes up long after nginx starts, so the upstream is
        # resolved per request instead of at startup.
        resolver = {
          addresses = [ "127.0.0.53" ];
          valid = "30s";
          ipv6 = false;
        };

        # Ends up in /var/cache/nginx/junos, the tmpfs above
        proxyCachePath.junos = {
          enable = true;
          keysZoneName = "junos";
          keysZoneSize = "1m";
          inactive = "30d";
          maxSize = "1800m";
        };

        virtualHosts.massflash-ztp = {
          default = true;
          extraConfig = ''
            set $ztp_upstream ${ztpUpstream};
            proxy_set_header Host ${ztpUpstream};
            proxy_max_temp_file_size 0;
          '';
          locations = {
            # The only location that caches. The lock makes switches booting
            # at the same time share a single download from upstream.
            "~ ^/images/(${ztpImageRegex})$".extraConfig = ''
              proxy_pass http://$ztp_upstream;
              proxy_cache junos;
              proxy_cache_key $uri;
              proxy_cache_valid 200 30d;
              proxy_ignore_headers X-Accel-Expires Expires Cache-Control Set-Cookie Vary;
              proxy_force_ranges on;
              proxy_cache_lock on;
              proxy_cache_lock_age 30m;
              proxy_cache_lock_timeout 30m;
              add_header X-Cache-Status $upstream_cache_status always;
            '';
            # Loader script and anything else next to the images: never cached
            "/images/".extraConfig = ''
              proxy_pass http://$ztp_upstream;
            '';
            "/".return = "404";
          };
        };
      };

      kea = {
        dhcp4 = {
          extraArgs = [
            # Disable Kea's "security checks". Without this, Kea refuses to run
            # the script we've configured to run via libdhcp_run_script.so
            # because it's not in the "supported path".
            "-X"
          ];
          enable = true;
          settings = {
            interfaces-config = {
              interfaces = [ "flash0.503" ];
              dhcp-socket-type = "raw";
            };
            valid-lifetime = 600;
            renew-timer = 300;
            rebind-timer = 400;
            option-def = keaOptionDefs;
            client-classes = keaClientClasses;
            # Both subnets live on the flashing vlan, the client class decides
            # which one a client is allowed into.
            shared-networks = [
              {
                name = "massflash";
                interface = "flash0.503";
                subnet4 = [
                  {
                    id = 1921682520;
                    subnet = "192.168.252.0/22";
                    client-classes = [ "massflash-default" ];
                    pools = [ { pool = "192.168.252.50-192.168.254.254"; } ];
                  }
                  {
                    id = 1921682510;
                    subnet = "${ztpNet}.0/24";
                    client-classes = [ "Juniper-EX-Series" ];
                    pools = [ { pool = "${ztpNet}.10-${ztpNet}.250"; } ];
                    option-data = [
                      {
                        name = "routers";
                        data = ztpStationIP;
                      }
                      {
                        name = "domain-name-servers";
                        data = ztpStationIP;
                      }
                    ];
                  }
                ];
              }
            ];
            loggers = [
              {
                name = "*";
                severity = "DEBUG";
              }
            ];
            hooks-libraries = [
              {
                library = "${pkgs.kea}/lib/kea/hooks/libdhcp_run_script.so";
                parameters = {
                  name = "${massflashHook}";
                  sync = false;
                };
              }
            ];
          };
        };
      };
    };
  };
}
