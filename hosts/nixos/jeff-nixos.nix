{
  config,
  options,
  pkgs,
  lib,
  inputs,
  modulesPath,
  ...
}:
with lib;
let
  system = pkgs.stdenv.hostPlatform.system;
  getMesaPkgs =
    pkgsBase: with pkgsBase; [
      libvdpau-va-gl
      libva
      libvdpau
      libva-vdpau-driver
    ];
  mesaPkgs = getMesaPkgs pkgs;
  mesaPkgs32 = getMesaPkgs pkgs.pkgsi686Linux;

  # Which GPU runs the Linux desktop. Set the BIOS primary display to match.
  #   "nvidia": RTX 4070 SUPER (0d:00.0) drives niri. libvirt/win10.xml still
  #             passes through this card, so win10 can't run in this mode.
  #   "amd":    RX 6400 (0c:00.0) drives niri. The NVIDIA card is bound to
  #             vfio-pci at boot and reserved for win10.
  hostGpu = "amd";
  nvidiaHost = hostGpu == "nvidia";
  hostGpuRenderNode = "/dev/dri/by-path/pci-0000:${if nvidiaHost then "0d" else "0c"}:00.0-render";
  # NVIDIA GPU + its HDMI audio function; only bound to vfio-pci in "amd" mode.
  nvidiaVfioIds = [
    "10de:2783"
    "10de:22bc"
  ];
  # Renesas USB controller, always reserved for VFIO.
  vfioIds = optionals (!nvidiaHost) nvidiaVfioIds ++ [ "1912:0014" ];
in
{
  imports = [
    (modulesPath + "/installer/scan/not-detected.nix")
    # Copied from relay: nix/shared-cpu-limit.nix + contrib/relay-cpu-group.py
    ../../modules/linux/services/_relay/nix/shared-cpu-limit.nix
  ];

  config = {
    # Shared CPU quota for nix-daemon + Relay subprocesses (relay.cpu/share-nix-daemon-cpu)
    relay.sharedCpuLimit.users = [ config.user.name ];
    nixpkgs.config.rocmSupport = true;
    host.optimize = true;
    modules = {
      linux.systemd-boot.enable = true;
      dev.enable-all = true;
      vfio.enable = true;
      desktop.enable = true;
      # desktop.amdgpu-fan = true;
      desktop.hyprland.extraConf = ''
        input {
            sensitivity = -0.5
            kb_options = ctrl:nocaps
        }
      '';
      desktop.hyprland.flake = false;
      desktop.hyprland.hyprlockFlake = false;
      desktop.niri.extraConf = ''
        input {
            // niri suspends on the power key by default, and an accidental
            // keyboard combo sends one. Leave it to logind (HandlePowerKey=ignore).
            disable-power-key-handling

            mouse {
                accel-speed -0.5
            }
        }

        debug {
            // Render on the GPU selected by hostGpu in jeff-nixos.nix, rather
            // than whichever one udev reports as boot_vga.
            render-drm-device "${hostGpuRenderNode}"
        }
      '';
      programs.firefox.profilePath = "wandke3d.default-1713652437057";
      programs.mpv.extraConf = ''
        vo=gpu
        gpu-context=waylandvk
        gpu-api=vulkan
      '';
      services.protonmail.enable = true;
      services.protonvpn = {
        enable = false;
        configFile = "/private/wg-quick/protonvpn-jeff-nixos-1-US-NY-290.conf";
      };
      services.mpd = {
        enable = true;
        musicDirectory = "/mnt/huge/Music";
      };
    };

    services.ddclient.enable = true;
    services.ddclient.configFile = "/private/ddclient.conf";
    services.ddclient.interval = "1h";

    # services.deluge.enable = true;
    # services.deluge.web.enable = true;

    services.guix = {
      enable = true;
      gc.enable = true;
    };

    systemd.user.services.scream-watchdog = {
      description = "Periodically restart Scream";
      wantedBy = [ "default.target" ];
      after = [ "scream.service" ];
      serviceConfig = {
        Type = "exec";
        ExecStart = pkgs.writeShellScript "scream-watchdog" ''
          while true; do
            ${pkgs.systemd}/bin/systemctl --user restart scream.service
            ${pkgs.coreutils}/bin/sleep 2m
          done
        '';
        Restart = "always";
        RestartSec = "2m";
      };
    };

    services.nginx = {
      enable = true;
      recommendedOptimisation = true;
      recommendedGzipSettings = true;
      virtualHosts."localhost" = {
        listen = [
          {
            addr = "localhost";
            port = 80;
          }
        ];
        locations."/" = {
          proxyPass = "http://localhost:8199";
          proxyWebsockets = true;
        };
      };
    };

    environment.systemPackages = with pkgs; [
      linux-firmware
      libguestfs
      # ansel # darktable
      amdgpu_top
      # Resolve bundles a Qt5 with only the xcb platform plugin, so it aborts at
      # startup under the session's QT_QPA_PLATFORM=wayland-egl. Force xcb (via
      # xwayland-satellite). The helper wrappers (blackmagicraw-player etc.)
      # exec $(dirname $0)/davinci-resolve, so they pick this up too. GPU
      # compute uses ROCm OpenCL from hardware.amdgpu.opencl in "amd" mode.
      # X11 clients get no scale from niri, so Resolve draws at 1x on the
      # 1.6667 outputs. Resolve sets QT_SCALE_FACTOR itself from its "UI
      # Display Scale" preference (DisplayScale in config.user.xml), which
      # overrides the environment and only takes 100, 150 or 200 (167 is
      # ignored), so pin that preference to 150 before each start.
      (symlinkJoin {
        name = "davinci-resolve-xcb";
        paths = [ davinci-resolve ];
        nativeBuildInputs = [ makeWrapper ];
        postBuild = ''
          rm $out/bin/davinci-resolve
          makeWrapper ${davinci-resolve}/bin/davinci-resolve $out/bin/davinci-resolve \
            --set QT_QPA_PLATFORM xcb \
            --run 'conf="$HOME/.local/share/DaVinciResolve/configs/config.user.xml"
          if [ -w "$conf" ]; then
            ${gnused}/bin/sed -i "s|<DisplayScale>[0-9]*</DisplayScale>|<DisplayScale>150</DisplayScale>|" "$conf"
          fi'
        '';
      })
      # Run Hub and the editors it installs inside Nixpkgs' FHS environment.
      unityhub
      (writeShellScriptBin "unity-editor" ''
        editor="''${UNITY_EDITOR_PATH:-$HOME/Unity/Hub/Editor/6000.3.24f1/Editor/Unity}"
        if [[ ! -x "$editor" ]]; then
          echo "Unity Editor not found at $editor" >&2
          echo "Install it with: unityhub --headless install --version 6000.3.24f1" >&2
          echo "Or set UNITY_EDITOR_PATH to another installed Editor/Unity binary." >&2
          exit 1
        fi
        exec ${unityhub.fhsEnv}/bin/unityhub-fhs-env "$editor" "$@"
      '')
    ];

    environment.etc = {
      "machines/win10.xml".source = ./libvirt/win10.xml;
    };

    ## create virtual proxy devices for usb devices passed to qemu
    ## - this is needed so that qemu "-object input-linux,evdev=..." won't break
    ##   if the host device is temporarily disconnected
    services.persistent-evdev = {
      enable = true;
      devices = {
        persist-keyboard0 = "usb-Topre_Corporation_HHKB_Professional-event-kbd";
        persist-mouse0 = "usb-SteelSeries_SteelSeries_Prime_Mini_Wireless-event-mouse";
        persist-mouse1 = "usb-SteelSeries_SteelSeries_Prime_Mini_Wireless-event-if02";
        persist-mouse2 = "usb-SteelSeries_SteelSeries_Prime_Mini_Wireless-if01-event-kbd";
        persist-steam0 = "usb-Valve_Software_Steam_Controller-event-mouse";
      };
    };

    virtualisation.libvirtd.qemu.verbatimConfig = ''
      cgroup_device_acl = [
        "/dev/null",
        "/dev/full",
        "/dev/zero",
        "/dev/random",
        "/dev/urandom",
        "/dev/ptmx",
        "/dev/kvm",
        "/dev/kqemu",
        "/dev/rtc",
        "/dev/hpet",
        "/dev/tpm0",
        "/dev/input/by-id/uinput-persist-keyboard0",
        "/dev/input/by-id/uinput-persist-mouse0",
        "/dev/input/by-id/uinput-persist-mouse1",
        "/dev/input/by-id/uinput-persist-mouse2",
        "/dev/input/by-id/uinput-persist-steam0"
      ]

      namespaces = []
    '';

    networking.interfaces.enp6s0.useDHCP = true;
    networking.bridges.br0.interfaces = [ "enp6s0" ];
    networking.dhcpcd.enable = true;
    networking.dhcpcd.allowInterfaces = [ "br0" ];
    systemd.services.br0-netdev.wantedBy = [ "multi-user.target" ];
    networking.extraHosts = ''
      127.0.0.1       localhost
    '';

    fileSystems = {
      "/" = {
        device = "/dev/disk/by-uuid/b7193db5-0bc4-4550-834f-2129b2f8cea2";
        fsType = "ext4";
      };
      "/boot" = {
        device = "/dev/disk/by-uuid/644B-90E7";
        fsType = "vfat";
      };
      "/mnt/root" = {
        device = "/dev/disk/by-uuid/b7193db5-0bc4-4550-834f-2129b2f8cea2";
        fsType = "ext4";
      };
      "/home" = {
        device = "/dev/disk/by-id/ata-Samsung_SSD_860_EVO_1TB_S3Z8NB0KB91974B-part1";
        fsType = "ext4";
      };
    };

    # boot.kernelPackages = pkgs.linuxPackages;
    boot.kernelPackages = pkgs.linuxPackages_zen;
    # boot.kernelPackages = pkgs.linuxPackages_latest;
    # boot.kernelPackages = pkgs.linuxPackages_6_6;
    # boot.kernelPackages = pkgs.linuxPackages_lqx;
    # boot.kernelPackages = pkgs.linuxPackages_cachyos;

    boot.kernelModules = [
      "kvm-amd"
      "i2c_dev"
    ]
    # The nvidia module only adds these when services.xserver is enabled, and
    # nvidia_drm (which provides /dev/dri for niri) has no PCI alias to autoload.
    ++ optionals nvidiaHost [
      "nvidia"
      "nvidia_modeset"
      "nvidia_drm"
      "nvidia_uvm"
    ];
    boot.initrd.availableKernelModules = [
      "nvme"
      "xhci_pci"
      "ahci"
      "usbhid"
      "usb_storage"
      "sd_mod"
    ];
    boot.initrd.kernelModules = [
      "vfio"
      "vfio_iommu_type1"
      "vfio_pci"
      "vfio_pci_core"
      "irqbypass"
      "iommufd"
    ];
    boot.blacklistedKernelModules = [ "nouveau" ] ++ optional (!nvidiaHost) "nvidia";
    boot.kernelParams = [
      "amd_iommu=on"
      "iommu=pt"
      "rd.driver.pre=vfio-pci"
      # "hugepagesz=1G"
      # "default_hugepagesz=1G"
      # "hugepages=17"
      "vfio-pci.ids=${concatStringsSep "," vfioIds}"
      "vfio-pci.disable_vga=1"
      # "vfio-pci.disable_idle_d3=1"
      # "pcie_aspm=off"
      "kvm.ignore_msrs=1"
      "kvm.report_ignored_msrs=0"
      "kvm_amd.nested=0"
      "mitigations=off"
      # The board's ACPI thermal zone (acpitz) is bogus: a fixed 16.8C reading
      # with a 20.8C critical trip, which it crosses after resume from suspend
      # and forces a shutdown. Real CPU/GPU temps come from k10temp/amdgpu.
      "thermal.crt=-1"
    ];

    hardware.cpu.amd.updateMicrocode = true;
    hardware.enableAllFirmware = true;

    hardware.graphics = {
      enable = true;
      enable32Bit = true;
      extraPackages = mesaPkgs;
      extraPackages32 = mesaPkgs32;
    };

    hardware.amdgpu = {
      opencl.enable = true;
      # Load amdgpu early only when it drives the desktop; in "nvidia" mode it
      # still loads later in boot as a secondary GPU.
      initrd.enable = !nvidiaHost;
    };

    # Proprietary driver (open kernel modules, recommended for Turing and newer).
    # videoDrivers is what turns on the hardware.nvidia module, even on Wayland.
    services.xserver.videoDrivers = mkIf nvidiaHost [ "nvidia" ];
    hardware.nvidia = mkIf nvidiaHost {
      package = config.boot.kernelPackages.nvidiaPackages.stable;
      open = true;
      modesetting.enable = true;
      # Saves VRAM across suspend/resume (NVreg_PreserveVideoMemoryAllocations).
      powerManagement.enable = true;
      nvidiaSettings = true;
    };
    # The driver's built-in "No VidMem Reuse" profile covers Hyprland, KWin, etc.
    # but not niri, which otherwise holds ~1 GiB of freed VRAM (niri wiki: Nvidia).
    environment.etc."nvidia/nvidia-application-profiles-rc.d/50-niri-vidmem-reuse.json" =
      mkIf nvidiaHost {
        text = builtins.toJSON {
          rules = [
            {
              pattern = {
                feature = "procname";
                matches = "niri";
              };
              profile = "No VidMem Reuse (niri)";
            }
          ];
          profiles = [
            {
              name = "No VidMem Reuse (niri)";
              settings = [
                {
                  key = "GLVidHeapReuseRatio";
                  value = 0;
                }
              ];
            }
          ];
        };
      };

    nix.settings.max-jobs = 3;
    nix.settings.cores = 16;

    ### autogenerated by installer, do not edit
    system.stateVersion = "22.11";
  };
}
