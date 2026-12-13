{
  description = "NixOS desktop configuration for nix-denay";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    nix-cachyos-kernel.url = "github:xddxdd/nix-cachyos-kernel/release";

    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    tg-ws-proxy = {
      url = "github:Flowseal/tg-ws-proxy";
      flake = false;
    };
  };

  outputs =
    { self, nixpkgs, home-manager, ... }@inputs:
    let
      nixcfgPath = "/etc/nixos";
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      homeManager = {
        useGlobalPkgs = true;
        useUserPackages = true;
        extraSpecialArgs = { inherit inputs nixcfgPath; };
      };

      overlay = import ./hosts/nix-denay/pkgs/overlay.nix { inherit inputs; };
    in
    {
      packages.${system} = {
        install = pkgs.callPackage ./install.nix {
          flakeSource = self;
        };
        recover-mount = pkgs.callPackage ./recover-mount.nix {
          rootDev = self.nixosConfigurations.nix-denay.config.fileSystems."/".device;
          espDev = self.nixosConfigurations.nix-denay.config.fileSystems."/boot".device;
        };
        filen = pkgs.callPackage ./common/pkgs/filen.nix { };
        secureboot-setup = pkgs.callPackage ./secureboot-setup.nix {
          cachyosEacSigningKey = self.nixosConfigurations.nix-denay.pkgs.cachyosKernels.cachyos-eac-signing-key;
        };
      };

      checks.${system} = {
        install = self.packages.${system}.install;
        recover-mount = self.packages.${system}.recover-mount;
        secureboot-setup = self.packages.${system}.secureboot-setup;
        filen = self.packages.${system}.filen;
        yubikey-tool = pkgs.callPackage ./common/pkgs/yubikey-tool.nix {
          hostName = "nix-denay";
          userName = "denay";
        };
        tg-ws-proxy = self.nixosConfigurations.nix-denay.pkgs.tg-ws-proxy;
        strata = self.nixosConfigurations.nix-denay.pkgs.strata;
        openbot = self.nixosConfigurations.nix-denay.pkgs.openbot;
      };

      nixosConfigurations.nix-denay = nixpkgs.lib.nixosSystem {
        specialArgs = { inherit inputs nixcfgPath; };
        modules = [
          ./hosts/nix-denay
          inputs.nix-cachyos-kernel.nixosModules.cachyos-eac
          inputs.nix-cachyos-kernel.nixosModules.epic-eac

          { nixpkgs.overlays = [ overlay inputs.nix-cachyos-kernel.overlays.pinned ]; }

          home-manager.nixosModules.home-manager
          {
            home-manager = homeManager // {
              backupFileExtension = "before-home-manager";
              users.denay = import ./hosts/nix-denay/home.nix;
            };
          }
        ];
      };
    };
}
