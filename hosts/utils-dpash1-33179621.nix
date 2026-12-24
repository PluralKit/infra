{ inputs, pkgs, lib, config, ... }:

{
  hardware.enableRedistributableFirmware = true;
  hardware.cpu.amd.updateMicrocode = true;
  boot.initrd.availableKernelModules = [ "xhci_pci" "usbhid" "usb_storage" "uas" "sr_mod" ];
  boot.initrd.kernelModules = [ ];
  boot.kernelModules = [ "kvm-amd" ];

  boot.swraid = {
    enable = true;
    mdadmConf = "MAILADDR root";
  };
  systemd.services."mdmonitor".serviceConfig = {
    ExecStart = [
      ""
      "${pkgs.mdadm}/sbin/mdadm --monitor --scan --syslog"
    ];
  };

  # grub config mirrored across both disks
  boot.loader.efi.canTouchEfiVariables = true;
  boot.loader.grub = {
    enable = true;
    efiSupport = true;
    device = "nodev";
    mirroredBoots = [
      { devices = [ "nodev" ]; path = "/boot"; }
      { devices = [ "nodev" ]; path = "/boot-fallback"; }
    ];
  };

  fileSystems = {
    "/" = {
      device = "/dev/disk/by-uuid/68fdd6be-c67d-4b8a-b9d5-bc04bf2761c1";
      fsType = "ext4";
    };
    "/boot" = {
      device = "/dev/disk/by-uuid/B84B-AACD";
      fsType = "vfat";
      options = [ "fmask=0077" "dmask=0077" ];
    };
    "/boot-fallback" = {
      device = "/dev/disk/by-uuid/B851-5FF3";
      fsType = "vfat";
      options = [ "fmask=0077" "dmask=0077" ];
    };
  };

  systemd.network = {
    netdevs."10-bond0" = {
      netdevConfig = {
        Kind = "bond";
        Name = "bond0";
        MACAddress = "90:5a:08:cd:67:e4";
      };
      bondConfig = {
        Mode = "802.3ad";
        MIIMonitorSec = "100ms";
        LACPTransmitRate = "fast";
        TransmitHashPolicy = "layer3+4";
      };
    };

    networks = {
      "30-eth0" = {
        matchConfig.Name = "eth0";
        networkConfig.Bond = "bond0";
      };
      "30-eth1" = {
        matchConfig.Name = "eth1";
        networkConfig.Bond = "bond0";
      };
      "40-bond0" = {
        matchConfig.Name = "bond0";
        address = [ "83.94.86.129/26" ];
        routes = [ { Gateway = "83.94.86.190"; } ];
        linkConfig.RequiredForOnline = "carrier";
      };
    };
  };

  pkTailscaleIp = "100.86.193.32";

  system.stateVersion = "25.05";

  services.redis.servers."pluralkit" = {
    enable = true;
    bind = "127.0.0.1 ${config.pkTailscaleIp}";
    port = 6379;
    openFirewall = lib.mkForce false;
    settings = {
      replicaof = "100.123.150.13 6379";
      replica-read-only = "yes";
      protected-mode = false;
    };
  };

  systemd.services.redis-pluralkit = {
    after = [ "tailscale-ready.service" ];
    wants = [ "tailscale-ready.service" ];
  };

  pkServerChecks = [
    { type = "systemd_service_running"; value = "redis-pluralkit"; }
  ];
}
