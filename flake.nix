{
  description = "ccs32clara-chademo: firmware for the Dongguan Longood CCS2 to CHAdeMO adapter";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    # Same commit as the libopencm3 git submodule; keep the two in sync.
    # An input (not `self.submodules`) so the build works without `git submodule update`.
    libopencm3 = {
      flake = false;
      url = "github:jsphuebner/libopencm3/3413ef88067558cba8be90be6aa339a33788f88e";
    };
  };

  outputs = { self, nixpkgs, libopencm3 }:
    let
      systems = [ "aarch64-linux" "x86_64-linux" ];
      forAll = f: nixpkgs.lib.genAttrs systems (s: f nixpkgs.legacyPackages.${s});

      # GCC 14 reproduces upstream's CI release binaries (20261104-575: all but one
      # operand-swapped compare). 13 and 15 generate different code; don't bump casually.
      gcc = pkgs: pkgs.gcc-arm-embedded-14;

      bin = "My407ccs2chademo.bin"; # the adapter's bootloader only accepts this file name
      version = "${builtins.substring 0 8 self.lastModifiedDate}-${self.shortRev or self.dirtyShortRev or "dirty"}";
      variants = map (c: c.name) (builtins.fromJSON (builtins.readFile ./configs.json)).configs;
    in {
      packages = forAll (pkgs: let
        firmware = pkgs.stdenvNoCC.mkDerivation {
          pname = "ccs32clara-chademo";
          inherit version;
          src = self;
          nativeBuildInputs = [ (gcc pkgs) pkgs.python3 ];
          postPatch = ''
            rmdir libopencm3
            cp -r ${libopencm3} libopencm3
            chmod -R u+w libopencm3
            patchShebangs libopencm3/scripts
          '';
          # Not `make get-deps`: it runs git. The version define replaces the Makefile's
          # `date`-based one, which would make the build irreproducible.
          buildPhase = ''
            runHook preBuild
            make -C libopencm3 TARGETS=stm32/f4 -j$NIX_BUILD_CORES
            make -j$NIX_BUILD_CORES 'EXTRACOMPILERFLAGS=-DGITHUB_VERSION=\"${version}\"'
            runHook postBuild
          '';
          installPhase = ''
            runHook preInstall
            install -Dm644 ${bin} $out/${bin}
            runHook postInstall
          '';
          dontFixup = true;
        };
      in {
        inherit firmware;
        default = firmware;
      }
      # One package per named config in configs.json (C09, V2X, ...), patched from
      # the default firmware by config.js, same as CI does.
      // nixpkgs.lib.genAttrs variants (name:
        pkgs.runCommand "ccs32clara-chademo-${name}-${version}" { nativeBuildInputs = [ pkgs.nodejs ]; } ''
          node ${self}/config.js ${firmware}/${bin} ${self}/configs.json ${name} $out/${bin}
        ''));

      devShells = forAll (pkgs: {
        default = pkgs.mkShellNoCC {
          packages = [ (gcc pkgs) pkgs.gnumake pkgs.python3 pkgs.nodejs ];
        };
      });
    };
}
