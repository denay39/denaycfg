{
  description = "NixOS desktop, server and macOS hosts";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    nix-cachyos-kernel.url = "github:xddxdd/nix-cachyos-kernel/release";

    nix-darwin = {
      url = "github:nix-darwin/nix-darwin/master";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    preservation.url = "github:nix-community/preservation/00be7f7dd1a11ae0605386f2272288de7cf33abe";

    spicetify-nix = {
      url = "github:Gerg-L/spicetify-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    tg-ws-proxy = {
      url = "github:Flowseal/tg-ws-proxy";
      flake = false;
    };

    google-sans-rounded = {
      url = "github:tiwa244/Google-Sans-Rounded";
      flake = false;
    };

    mignon-icon-theme = {
      url = "github:igorfmoraes/Mignon-icon-theme";
      flake = false;
    };

    mattpocock-skills = {
      url = "github:mattpocock/skills";
      flake = false;
    };

    waydroid-nvidia-src = {
      url = "github:Shiro836/waydroid-nvidia/v0.4.0";
      flake = false;
    };

    waydroid-nvidia = {
      url = "github:yigexuanmu/waydroid-nvidia-nix/28a092527b56f3ddba4592083bc7154d84599d79";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.wnv-src.follows = "waydroid-nvidia-src";
    };
  };

  outputs =
    { self, nixpkgs, home-manager, ... }@inputs:
    let
      nixcfgPath = "/etc/nixos";
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      darwinPkgs = nixpkgs.legacyPackages.aarch64-darwin;
      homeManager = {
        useGlobalPkgs = true;
        useUserPackages = true;
        extraSpecialArgs = { inherit inputs nixcfgPath; };
      };

      overlay = import ./hosts/nix/pkgs/overlay.nix { inherit inputs; };
    in
    {
      packages.${system} = {
        install = pkgs.callPackage ./install.nix { };
        recover-mount = pkgs.callPackage ./recover-mount.nix {
          nixLuks = self.nixosConfigurations.nix.config.boot.initrd.luks.devices.cryptroot.device;
          nixEsp = self.nixosConfigurations.nix.config.fileSystems."/boot".device;
          serverLuks = self.nixosConfigurations.nixos-server.config.boot.initrd.luks.devices.cryptroot.device;
          serverEsp = self.nixosConfigurations.nixos-server.config.fileSystems."/boot".device;
        };
        filen = pkgs.callPackage ./common/pkgs/filen.nix { };
        secureboot-setup = pkgs.callPackage ./secureboot-setup.nix {
          cachyosEacSigningKey = self.nixosConfigurations.nix.pkgs.cachyosKernels.cachyos-eac-signing-key;
        };
      };
      packages.aarch64-darwin = {
        filen = darwinPkgs.callPackage ./common/pkgs/filen.nix { };
      };

      checks.${system} = let
        mihomoConfig = pkgs.callPackage ./common/pkgs/mihomo-config { };
      in {
        install = self.packages.${system}.install;
        recover-mount = self.packages.${system}.recover-mount;
        secureboot-setup = self.packages.${system}.secureboot-setup;
        filen = self.packages.${system}.filen;
        mihomo-config = mihomoConfig;
        mihomo-template = pkgs.callPackage ./common/pkgs/mihomo-template.nix {
          mihomo-config = mihomoConfig;
        };
        vpn = pkgs.callPackage ./common/pkgs/vpn.nix { };
        yubikey-tool = pkgs.callPackage ./common/pkgs/yubikey-tool.nix { };
        tg-ws-proxy = self.nixosConfigurations.nix.pkgs.tg-ws-proxy;
        waydroid-pinch = self.nixosConfigurations.nix.pkgs.waydroid-pinch;
        strata = self.nixosConfigurations.nix.pkgs.strata;
        openbot-asar = (pkgs.callPackage ./hosts/nixos-server/pkgs/openbot { }).asar;
        vault-sync = pkgs.callPackage ./hosts/nixos-server/pkgs/vault-sync { };
      };

      nixosConfigurations.nixos-server = nixpkgs.lib.nixosSystem {
        specialArgs = { inherit inputs nixcfgPath; };
        modules = [
          ./hosts/nixos-server
          home-manager.nixosModules.home-manager
          {
            home-manager = homeManager // {
              backupFileExtension = "before-home-manager";
              users.ri = import ./hosts/nixos-server/home.nix;
            };
          }
        ];
      };

      darwinConfigurations.ne = inputs.nix-darwin.lib.darwinSystem {
        specialArgs = { inherit inputs nixcfgPath; };
        modules = [
          ./hosts/ne
          home-manager.darwinModules.home-manager
          {
            home-manager = homeManager // {
              backupFileExtension = "before-nix-darwin";
              users.rii = import ./hosts/ne/home.nix;
            };
          }
        ];
      };

      nixosConfigurations.nix = nixpkgs.lib.nixosSystem {
        specialArgs = { inherit inputs nixcfgPath; };
        modules = [
          ./hosts/nix
          inputs.nix-cachyos-kernel.nixosModules.cachyos-eac
          inputs.nix-cachyos-kernel.nixosModules.epic-eac

          { nixpkgs.overlays = [ overlay inputs.nix-cachyos-kernel.overlays.pinned ]; }

          home-manager.nixosModules.home-manager
          {
            home-manager = homeManager // {
              backupFileExtension = "before-home-manager";
              users.ri = import ./hosts/nix/home.nix;
            };
          }
        ];
      };
    };
}
