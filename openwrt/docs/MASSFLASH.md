# Massflash

## Overview

Leverages `openwrt/scripts/massflash` and `kea` to provide a way to flash openwrt APs with new images prior to the
scale conference.

## Prereqs

We have nixos configurations defined for both x86 and Raspberry Pi.

### x86

Build the livecd:

```
$ nix build .#nixosConfigurations.massflashX86.config.system.build.isoImage
```

### Raspberry Pi

Build a Raspberry Pi image:

```
$ nix build .#nixosConfigurations.massflashPi.config.system.build.sdImage
```

## Next steps

Connect the flashing interface to the bridge:

```
~$ sudo addtobr enp0s26u1u2
```

Setup wifi:

```
~$ sudo systemctl start wpa_supplicant
```

Add wireless config:

```
wpa_passphrase <SSID> <password> | sudo tee /etc/wpa_supplicant.conf
```

Trigger a reload:

```
~$ wpa_cli reconfigure
```

Create the directory layout expected for flashing. (You might want to run
this on your personal machine and copy this to the massflash machine via USB):

```
$ nix run .#massflash-generate-persist -- [id_priv] /persist/massflash
```

Where `id_priv` is a path to the private key used to log into the APs.

## Juniper switch ZTP

The same station can Zero Touch Provision Juniper EX2300-C and EX4300 switches. The process itself is described in
[ztp-dhcp-configuration.md](../../switch-configuration/examples_and_references/ztp-dhcp-configuration.md). The switch
models and their JunOS images are listed in `ztpModels` in `nix/nixos-modules/massflash/configuration.nix`.

Wifi has to be up first: the switch downloads its image and config itself and reaches the internet through the
station.

A factory default switch does DHCP untagged, so the interface it is plugged into has to be added to the bridge as an
untagged port (APs keep using the plain `addtobr <interface>`):

```
~$ sudo addtobr enp0s26u1u3 untagged
```

Then connect the management port of the switch and reset it to factory defaults:

```
> request system zeroize
```

The JunOS images are fetched from the upstream ZTP server through a cache on the station, so only the first switch
of each model waits for the download from upstream. The cache lives in RAM (up to 2G in `/var/cache/nginx/junos`) and
is empty again after a reboot. Nothing but the JunOS images is cached.

Optionally fill the cache before plugging in a batch of switches:

```
~$ curl -o /dev/null http://192.168.252.1/images/junos-arm-32-25.2R1.9.tgz
~$ curl -o /dev/null http://192.168.252.1/images/jinstall-ex-4300-21.4R3.15-signed.tgz
```

Check if an image is served from the cache (`HIT`) or from upstream (`MISS`):

```
~$ curl -sI http://192.168.252.1/images/junos-arm-32-25.2R1.9.tgz | grep X-Cache-Status
```

Throw away the cached images, for example after a bad download:

```
~$ sudo find /var/cache/nginx/junos -type f -delete
```

Notes:

- The EX2300 and EX4300 lose their ZTP configuration during the JunOS upgrade and have to be zeroized a second time
  once they are back up.
- Other Juniper EX models get an address and internet access but are not provisioned.
- `massflash` is never run against a Juniper switch.

## Known issues

- DHCP client requests are duplicated on AP startup. You may see this in the logs, but there is no issue with this happening.
  In the future it might be a good idea to investigate to see why the interfaces are yoyo'ing at boot and sending multiple requests.
- `massflash` assumes it's being called by kea script plugin. The following arg is passed to the `massflash` script and environment variables
  are assumed to be present:

```
arg: lease4_renew
env: QUERY4_TYPE, LEASE4_ADDRESS, LEASE4_HWADDR
```

## Running oneoff

One off to run the `massflash`:

```
export QUERY4_TYPE=DHCPREQUEST
export LEASE4_ADDRESS=<IP>
massflash lease4_renew
```
