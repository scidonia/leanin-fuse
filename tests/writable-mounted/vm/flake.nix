{
  description = "Privileged NixOS QEMU VM for mounted writable projection verification";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/151fa4e8ddfdd8dd25d945ad94ed54a13de9f6e4";
  };

  outputs = { self, nixpkgs }:
    let
      system = "x86_64-linux";
      nixos = nixpkgs.lib.nixosSystem {
        system = system;
        modules = [
          ({ config, pkgs, ... }: {
            virtualisation.vmVariant = {
              virtualisation.diskImage = null;
              virtualisation.memorySize = 2048;
              virtualisation.cores = 2;
              virtualisation.graphics = false;
              virtualisation.qemu.forceAccel = true;
            };

            boot.kernelPackages = pkgs.linuxPackages;
            boot.kernelModules = [ "fuse" ];

            environment.systemPackages = with pkgs; [
              python3
              fuse3
              bash
              coreutils
              kmod
              util-linux
              gnugrep
              findutils
              gnused
            ];

            environment.etc."kernel-config".source = pkgs.linuxPackages.kernel.configfile;

            systemd.services.writable-mounted-vm = {
              description = "Mounted writable projection privileged guest verification";
              wantedBy = [ "multi-user.target" ];
              unitConfig.RequiresMountsFor = [ "/tmp/shared" ];
              serviceConfig = {
                Type = "oneshot";
                TimeoutStartSec = "300";
              };
              script = ''
                set +e
                export PATH=/run/current-system/sw/bin:/run/wrappers/bin:$PATH
                if [ ! -f /tmp/shared/guest_test.sh ]; then
                  echo "ERROR guest service: /tmp/shared/guest_test.sh is missing" >> /tmp/shared/guest.log
                  echo 1 > /tmp/shared/status
                  sync
                  ${pkgs.systemd}/bin/systemctl poweroff -f
                  exit 0
                fi
                mkdir -p /tmp/wm
                cp /tmp/shared/guest_test.sh /tmp/wm/guest_test.sh
                chmod +x /tmp/wm/guest_test.sh
                WM_POWEROFF=${pkgs.systemd}/bin/systemctl bash /tmp/wm/guest_test.sh
                rc=$?
                if [ ! -f /tmp/shared/status ]; then
                  echo "ERROR guest service: guest_test exited $rc without writing status" >> /tmp/shared/guest.log
                  echo 1 > /tmp/shared/status
                  sync
                  ${pkgs.systemd}/bin/systemctl poweroff -f
                fi
              '';
            };

            system.stateVersion = "25.11";
          })
        ];
      };
    in {
      packages.${system} = {
        vm = nixos.config.system.build.vm;
        default = nixos.config.system.build.vm;
      };
    };
}
