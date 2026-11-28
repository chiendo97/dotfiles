{
  description = "Home Manager configuration";

  # --- Flake Inputs ---
  # External dependencies fetched and pinned via flake.lock.
  # "follows" ensures inputs share the same nixpkgs to avoid duplicate evaluations.
  inputs = {
    # Main package repository — tracking the rolling unstable channel
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";

    # Podman updates are independent of the main package set.
    podman-nixpkgs.url = "github:nixos/nixpkgs/nixpkgs-unstable";

    # Declarative user-environment manager (dotfiles, packages, services)
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Nightly Neovim builds overlay
    neovim-nightly-overlay = {
      url = "github:nix-community/neovim-nightly-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Age-encrypted secrets management for NixOS / Home Manager
    agenix = {
      url = "github:ryantm/agenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Build NixOS images in alternative formats (Proxmox VMA, LXC, qcow2, etc.)
    nixos-generators = {
      url = "github:nix-community/nixos-generators";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  # --- Flake Outputs ---
  # Destructure all inputs so they can be referenced below.
  outputs =
    { nixpkgs, podman-nixpkgs, home-manager, neovim-nightly-overlay, agenix, nixos-generators, ... }:
    let
      # Helper function to build a Home Manager configuration.
      # Arguments:
      #   system       — architecture string, e.g. "x86_64-linux" or "aarch64-darwin"
      #   username     — the user account name
      #   extraModules — optional list of additional Nix modules to include
      mkHomeConfiguration = { system, username, extraModules ? [] }:
        let
          # Instantiate nixpkgs for the target system with unfree packages
          # and the Neovim nightly overlay.
          pkgs = import nixpkgs {
            inherit system;
            config.allowUnfree = true;
            overlays = [
              neovim-nightly-overlay.overlays.default
              (final: prev: nixpkgs.lib.optionalAttrs prev.stdenv.hostPlatform.isDarwin {
                podman = podman-nixpkgs.legacyPackages.${system}.podman;
              })
            ];
          };

          # Derive the home directory path based on the OS
          homeDirectory = if pkgs.stdenv.hostPlatform.isDarwin then "/Users/${username}" else "/home/${username}";
        in
        home-manager.lib.homeManagerConfiguration {
          inherit pkgs;

          # Extra arguments passed to every module (accessible as function args in home.nix, etc.)
          extraSpecialArgs = {
            inherit homeDirectory username;
          };

          # Modules composing this configuration:
          #   1. agenix — enables age.secrets options in Home Manager
          #   2. home.nix — main user configuration
          #   3. any extra per-host modules
          modules = [
            agenix.homeManagerModules.default
            ./uv-tools.nix
            ./cargo-tools.nix
            ./home.nix
          ] ++ extraModules;
        };
    in
    {
      # --- Home Manager Configurations ---
      # Each key is a profile name used with: home-manager switch --flake .#<name>
      homeConfigurations = {
        # Personal Linux workstation with rootless Podman.
        "cle" = mkHomeConfiguration {
          system = "x86_64-linux";
          username = "cle";
          extraModules = [ ./modules/personal-secrets.nix ];
        };

        # Uriel development machine with work secrets and rootless Podman.
        "uriel-dev" = mkHomeConfiguration {
          system = "x86_64-linux";
          username = "cle";
          extraModules = [ ./modules/uriel-secrets.nix ];
        };

        # Selfhost Proxmox VM with personal secrets and the system Docker daemon.
        "selfhost-pve" = mkHomeConfiguration {
          system = "x86_64-linux";
          username = "cle";
          extraModules = [
            ./modules/personal-secrets.nix
            ./profiles/selfhost-pve.nix
          ];
        };

        # Personal macOS workstation with a Podman machine and Uriel work secrets.
        "chiendo97" = mkHomeConfiguration {
          system = "aarch64-darwin";
          username = "chiendo97";
          extraModules = [
            ./modules/personal-secrets.nix
            ./modules/uriel-secrets.nix
          ];
        };
      };

      # --- NixOS System Configurations ---
      # Full system configs built with: nixos-rebuild switch --flake .#nixos-cle
      nixosConfigurations = {
        "nixos-cle" = nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          modules = [
            agenix.nixosModules.default
            ./hosts/nixos-cle/configuration.nix
          ];
        };

        # Proxmox VM — managed with `nixos-rebuild switch --flake .#homelab-pve`
        # after the initial image has been imported.
        "homelab-pve" = nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          modules = [
            agenix.nixosModules.default
            ./hosts/homelab-pve/hardware-configuration.nix
            ./hosts/homelab-pve/configuration.nix
          ];
        };

        # Independent clone of homelab-pve with the same NixOS configuration.
        "obi-pve" = nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          modules = [
            agenix.nixosModules.default
            ./hosts/homelab-pve/hardware-configuration.nix
            ./hosts/homelab-pve/configuration.nix
            ({ lib, ... }: {
              networking.hostName = lib.mkForce "obi-pve";
              services.tailscale.enable = lib.mkForce true;
              fileSystems."/srv/selfhost/zk".enable = lib.mkForce false;
            })
          ];
        };

        # Selfhost Proxmox VM. Replaces the old Debian Docker VM.
        "selfhost-pve" = nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          modules = [
            agenix.nixosModules.default
            ./hosts/selfhost-pve/configuration.nix
          ];
        };
      };

      # --- Build artifacts ---
      # Proxmox VMA image: `nix build .#homelab-pve-image`
      # Output: result/vzdump-qemu-*.vma.zst — restore via Proxmox UI or `qmrestore`.
      packages.x86_64-linux = {
        homelab-pve-image = nixos-generators.nixosGenerate {
          system = "x86_64-linux";
          format = "proxmox";
          modules = [
            ./hosts/homelab-pve/configuration.nix
            {
              proxmox.qemuConf = {
                name = "homelab-pve";
                cores = 4;
                memory = 8192;
              };
            }
          ];
        };

        selfhost-pve-image = nixos-generators.nixosGenerate {
          system = "x86_64-linux";
          format = "proxmox";
          modules = [
            agenix.nixosModules.default
            ./hosts/selfhost-pve/configuration.nix
            {
              proxmox.qemuConf = {
                name = "selfhost-pve";
                cores = 8;
                memory = 12288;
              };
            }
          ];
        };
      };
    };
}
