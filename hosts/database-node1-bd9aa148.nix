{ inputs, pkgs, lib, config, ... }:

let
  postgresUid = 418;
  postgresGid = 418;

  pkgs-postgres-pin = inputs.nixpkgs-postgres.legacyPackages.x86_64-linux;

  mkPostgresService = import ../nixosModules/database.nix { pkgs = pkgs-postgres-pin; lib = lib; config = config; };
  mkPostgresExporter = import ../nixosModules/pgexporter.nix { pkgs = pkgs-postgres-pin; lib = lib; };
  pluralkit-scripts = pkgs.callPackage ../packages/pluralkit-scripts {};

  walg_options = {
    S3_DISABLE_100_CONTINUE = "true";
    WALG_NETWORK_RATE_LIMIT = "329145600";
    WALG_UPLOAD_CONCURRENCY = "8";
  };
in
{
  hardware.cpu.amd.updateMicrocode = true;
  boot.initrd.availableKernelModules = [ "xhci_pci" "nvme" "ahci" "usb_storage" "usbhid" "sr_mod" ];
  boot.initrd.kernelModules = [ "dm-snapshot" ];
  boot.kernelModules = [ "kvm-amd" ];
  boot.kernelParams = [
    "hugepagesz=2M"
    "hugepages=44000"
  ];

  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.efiSysMountPoint = "/boot";
  boot.loader.efi.canTouchEfiVariables = true;

  boot.swraid = {
    enable = true;
    mdadmConf = "ARRAY /dev/md0 level=raid1 num-devices=2 metadata=1.2 UUID=013e207e:6160fbd5:7eef3d59:91b4776e devices=/dev/nvme0n1p2,/dev/nvme1n1p2";
  };
  systemd.services."mdmonitor".serviceConfig = {
    ExecStart = [
      ""
      "${pkgs.mdadm}/sbin/mdadm --monitor --scan --syslog"
    ];
  };

  environment.etc.crypttab = {
    mode = "0600";
    text = ''
      # <volume-name> <encrypted-device> [key-file] [options]
      appdata_storage UUID=37b0f87a-011f-4955-8208-257ff2d434eb /etc/pluralkit/appdata.key
    '';
  };

  fileSystems."/" =
    { device = "/dev/disk/by-label/NIXROOT";
      fsType = "ext4";
    };
  fileSystems."/boot" =
    { device = "/dev/disk/by-label/NIXBOOT";
      fsType = "vfat";
    };
  fileSystems."/mnt/appdata" =
    { device = "/dev/disk/by-label/appdata";
      fsType = "ext4";
    };

  pluralkit.bond-setup = {
    enable = true;

    bondAddresses = [ "192.168.20.10/24" ];
    bondGateway = "192.168.20.254";

    vlans = {
      "public" = {
        id = 10;
        addresses = [ "91.208.228.69/28" ];
        gateway4 = "91.208.228.65";
        metric = 100;
      };
    };
  };

  networking.firewall.trustedInterfaces = [ "fly" "fly-mpg-wg" "flympg-messages" ];
  networking.wg-quick.interfaces.fly = {
    address = [ "fdaa:9:e856:a7b:910f:0:a:102/120" ];
    privateKeyFile = "/opt/fly-wg-privkey";
    peers = [{
      publicKey = "j0WUwN5RXh/rwu4tYtaqrXjDAjVlzJgdMLfUHYwxVAQ=";
      endpoint = "sjc2.gateway.6pn.dev:51820";
      allowedIPs = [ "fdaa:9:e856::/48" ];
      persistentKeepalive = 15;
    }];
  };

  pkTailscaleIp = "100.123.150.13";
  system.stateVersion = "25.05";

  services.redis.servers."pluralkit" = {
    enable = true;
    bind = "127.0.0.1 ${config.pkTailscaleIp} ${(builtins.head (lib.splitString "/" (builtins.head config.networking.wg-quick.interfaces.fly.address)))}";
    port = 6379;
    openFirewall = lib.mkForce false;
    settings = {
      protected-mode = false;
      io-threads = 8;
      tcp-backlog = 511;
    };
  };

  users.groups.postgres.gid = postgresGid;
  users.users.postgres = {
    name = "postgres";
    uid = postgresUid;
    group = "postgres";
    description = "PostgreSQL server user for PluralKit";
    createHome = false;
    isSystemUser = true;
    useDefaultShell = true;
  };

  users.groups.postgres_exporter = { };
  users.users.postgres_exporter = {
    isSystemUser = true;
    group = "postgres_exporter";
  };
  services.vmagent.prometheusConfig.scrape_configs = [{
    job_name = "postgres-exporter";
    static_configs = [
      { targets = [ "127.0.0.1:9432" ]; labels.pg_instance = "pluralkit"; }
      { targets = [ "127.0.0.1:9434" ]; labels.pg_instance = "messages"; }
    ];
  }];

  environment.systemPackages = [
    pkgs-postgres-pin.postgresql_18
  ];

  systemd.services = {
    redis-pluralkit = {
      after = [ "tailscale-ready.service" ];
      wants = [ "tailscale-ready.service" ];
    };

    pluralkit-db-data = mkPostgresService "pluralkit-db-data" {
      package = pkgs.postgresql_18;
      dataDir = "/mnt/appdata/postgres-data";
      listenPort = 5432;
      extraSettings = {
        huge_pages = "try";
        shared_buffers = "50GB";
        effective_cache_size = "65GB";
        min_wal_size = "1GB";
        max_wal_size = "4GB";

        maintenance_work_mem = "8GB";
        wal_buffers = "16MB";
        autovacuum_max_workers = 4;
        autovacuum_work_mem = "2GB";
        max_worker_processes = 14;
        max_parallel_workers_per_gather = 4;
        max_parallel_workers = 14;
        max_parallel_maintenance_workers = 4;
        random_page_cost = 1.1;
        effective_io_concurrency = 300;
        checkpoint_completion_target = 0.9;
      };
      backupSettings = {
        s3dir = "data";
        database = "pluralkit";
      };
      extraListen = [ (builtins.head (lib.splitString "/" (builtins.head config.networking.wg-quick.interfaces.fly.address))) "fdaa:157:4cf9:a7b:910f:1aa4:950a:4102" ];
      extraPgHba = [
        "host all all ${builtins.head (builtins.head config.networking.wg-quick.interfaces.fly.peers).allowedIPs} md5"
        "host replication mpg_standby_repl fdaa::/16 scram-sha-256"
      ];
    };
    pg-exporter-data = mkPostgresExporter "pluralkit-db-data" {
      dbName = "pluralkit";
      pgPort = 5432;
      listenPort = 9432;
    };

    pluralkit-db-messages = mkPostgresService "pluralkit-db-messages" {
      package = pkgs.postgresql_18;
      dataDir = "/mnt/appdata/messages";
      listenPort = 5434;
      extraSettings = {
        huge_pages = "try";
        max_locks_per_transaction = 256;
        shared_buffers = "32GB";
        effective_cache_size = "40GB";
        min_wal_size = "1GB";
        max_wal_size = "4GB";

        maintenance_work_mem = "8GB";
        wal_buffers = "16MB";
        autovacuum_max_workers = 4;
        autovacuum_work_mem = "2GB";
        max_worker_processes = 14;
        max_parallel_workers_per_gather = 4;
        max_parallel_workers = 14;
        max_parallel_maintenance_workers = 4;
        random_page_cost = 1.1;
        effective_io_concurrency = 300;
        checkpoint_completion_target = 0.9;
      };
      backupSettings = {
        s3dir = "messages";
        database = "messages";
      };
      extraListen = [
        (builtins.head (lib.splitString "/" (builtins.head config.networking.wg-quick.interfaces.fly.address)))
        "fdaa:157:9492:a7b:910f:7277:2b62:d002"
      ];
      extraPgHba = [
        "host all all ${builtins.head (builtins.head config.networking.wg-quick.interfaces.fly.peers).allowedIPs} md5"
        "host replication mpg_standby_repl fdaa::/16 scram-sha-256"
      ];
    };
    pg-exporter-messages = mkPostgresExporter "pluralkit-db-messages" {
      dbName = "messages";
      pgPort = 5434;
      listenPort = 9434;
    };

    "pluralkit-backup" = {
      script = ''
        ${pluralkit-scripts}/bin/pk-walg data 5432 pluralkit backup-push /mnt/appdata/postgres-data
      '';
      environment = walg_options;
      serviceConfig = {
        Type = "oneshot";
        User = "postgres";
      };
    };
    "pluralkit-messages-backup" = {
      script = ''
        ${pluralkit-scripts}/bin/pk-walg messages 5434 messages backup-push /mnt/appdata/messages
      '';
      environment = walg_options;
      serviceConfig = {
        Type = "oneshot";
        User = "postgres";
      };
    };
  };

  systemd.timers = {
    "pluralkit-backup" = {
      wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "Sun *-*-* 00:00:00";
          Persistent = true;
          Unit = "pluralkit-backup.service";
        };
    };
    "pluralkit-messages-backup" = {
      wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "Sun *-*-* 01:00:00";
          Persistent = true;
          Unit = "pluralkit-messages-backup.service";
        };
    };
  };

  pkServerChecks = [
    { type = "systemd_service_running"; value = "redis-pluralkit"; }
    { type = "systemd_service_running"; value = "pluralkit-db-data"; }
    { type = "systemd_service_running"; value = "pluralkit-db-messages"; }
    { type = "systemd_service_running"; value = "pg-exporter-data"; }
    { type = "systemd_service_running"; value = "pg-exporter-messages"; }
  ];
}
