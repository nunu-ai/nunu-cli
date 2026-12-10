{
  description = "nunu.ai CLI for uploading build artifacts";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

    crane.url = "github:ipetkov/crane";
    fenix = {
      url = "github:nix-community/fenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    flake-utils.url = "github:numtide/flake-utils";

    advisory-db = {
      url = "github:rustsec/advisory-db";
      flake = false;
    };
  };

  nixConfig = {
    extra-substituters = [ "https://nix.nunu.ai" ];
    extra-trusted-public-keys = [ "nix.nunu.ai:Ny6XbPOvwxCHlH1xK+6i8qwhBxFQj6O053aH4gEVn7U=" ];
  };

  outputs =
    {
      self,
      nixpkgs,
      crane,
      fenix,
      flake-utils,
      advisory-db,
      ...
    }:
    flake-utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = nixpkgs.legacyPackages.${system};

        windowsPkgs = import nixpkgs {
          localSystem = system;
          crossSystem = {
            config = "x86_64-w64-mingw32";
            libc = "msvcrt";
          };
        };

        toolchain =
          with fenix.packages.${system};
          combine (
            [
              default.toolchain
              stable.rust-src
            ]
            ++ lib.optionals pkgs.stdenv.hostPlatform.isLinux [
              targets.x86_64-pc-windows-gnu.latest.rust-std
              targets.x86_64-unknown-linux-musl.latest.rust-std
            ]
            ++ lib.optionals (pkgs.stdenv.hostPlatform.isDarwin && pkgs.stdenv.hostPlatform.isAarch64) [
              targets.x86_64-apple-darwin.latest.rust-std
            ]
          );

        inherit (pkgs) lib;

        craneLib = (crane.mkLib pkgs).overrideToolchain toolchain;
        windowsCraneLib = (crane.mkLib windowsPkgs).overrideToolchain (_: toolchain);
        src = lib.cleanSourceWith {
          src = lib.cleanSource ./.;
          # Keep the HTML template embedded by include_str! during compilation.
          filter = path: type: craneLib.filterCargoSources path type || lib.hasSuffix ".html" path;
        };

        # Common arguments can be set here to avoid repeating them later
        commonArgs = {
          inherit src;
          strictDeps = true;
          doCheck = false;

          buildInputs =
            [ ]
            ++ lib.optionals pkgs.stdenv.hostPlatform.isDarwin [
              pkgs.libiconv
            ];
        };

        # Release binaries are copied out of the Nix store and must therefore
        # only depend on libraries provided by macOS. Nix's linker resolves
        # `-liconv` to the store path from buildInputs, so rewrite it to the
        # ABI-compatible system library before publishing the binary.
        darwinStandaloneArgs = lib.optionalAttrs pkgs.stdenv.hostPlatform.isDarwin {
          nativeBuildInputs = [ pkgs.darwin.autoSignDarwinBinariesHook ];

          postFixup = ''
            binary="$out/bin/nunu-cli"
            nix_iconv="${pkgs.libiconv}/lib/libiconv.2.dylib"

            if otool -L "$binary" | sed '1d' | grep -Fq "$nix_iconv"; then
              install_name_tool -change "$nix_iconv" /usr/lib/libiconv.2.dylib "$binary"
            fi

            nix_dependencies=$(otool -L "$binary" | sed '1d' | grep -F /nix/store/ || true)
            if [ -n "$nix_dependencies" ]; then
              echo "macOS release binary contains non-portable Nix store dependencies:" >&2
              echo "$nix_dependencies" >&2
              exit 1
            fi
          '';
        };

        # Build *just* the cargo dependencies, so we can reuse
        # all of that work (e.g. via cachix) when running in CI
        cargoArtifacts = craneLib.buildDepsOnly commonArgs;

        windowsArgs = commonArgs // {
          CARGO_BUILD_TARGET = "x86_64-pc-windows-gnu";
          buildInputs = commonArgs.buildInputs ++ [ windowsPkgs.windows.pthreads ];
        };

        windowsCargoArtifacts = windowsCraneLib.buildDepsOnly windowsArgs;

        # Regular build (for local development and Darwin)
        nunu-cli = craneLib.buildPackage (
          commonArgs
          // darwinStandaloneArgs
          // {
            inherit cargoArtifacts;
          }
        );

        # macOS x86_64 build (Darwin only - cross-compilation from ARM64)
        nunu-cli-macos-x86_64 = lib.optionalAttrs (pkgs.stdenv.hostPlatform.isDarwin && pkgs.stdenv.hostPlatform.isAarch64) (
          craneLib.buildPackage (
            commonArgs
            // darwinStandaloneArgs
            // {
              inherit cargoArtifacts;
              CARGO_BUILD_TARGET = "x86_64-apple-darwin";
            }
          )
        );

        # Static Linux build (Linux only - for releases)
        nunu-cli-linux-musl = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux (
          craneLib.buildPackage (
            commonArgs
            // {
              inherit cargoArtifacts;
              CARGO_BUILD_TARGET = "x86_64-unknown-linux-musl";
              CARGO_BUILD_RUSTFLAGS = "-C target-feature=+crt-static";
              CC_x86_64_unknown_linux_musl = "${pkgs.pkgsStatic.stdenv.cc}/bin/${pkgs.pkgsStatic.stdenv.cc.targetPrefix}cc";
              AR_x86_64_unknown_linux_musl = "${pkgs.pkgsStatic.stdenv.cc}/bin/${pkgs.pkgsStatic.stdenv.cc.targetPrefix}ar";
            }
          )
        );

        # Windows build (Linux only - cross-compilation)
        nunu-cli-windows = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux (
          windowsCraneLib.buildPackage (
            windowsArgs
            // {
              cargoArtifacts = windowsCargoArtifacts;
            }
          )
        );

        scripts = {
          bump-version = pkgs.writeShellScriptBin "bump-version" ''
            set -euo pipefail
            export PATH="$PATH:${
              pkgs.lib.makeBinPath [
                pkgs.convco
                pkgs.cargo
                pkgs.cargo-release
              ]
            }"

            cur_version=$(convco version --prefix v)
            version=$(convco version --bump --prefix v)
            if [ "$cur_version" = "$version" ]; then
              echo "nunu-cli does not require version bump from v$version"
              exit 0
            fi
            echo "Releasing nunu-cli v$version"
            cargo release --no-confirm --no-publish --execute $version
          '';
        };
      in
      {
        checks = {
          # Run clippy (and deny all warnings) on the crate source
          nunu-cli-clippy = craneLib.cargoClippy (
            commonArgs
            // {
              inherit cargoArtifacts;
              cargoClippyExtraArgs = "--all-targets -- --deny warnings";
            }
          );

          nunu-cli-doc = craneLib.cargoDoc (
            commonArgs
            // {
              inherit cargoArtifacts;
            }
          );

          # Check formatting
          nunu-cli-fmt = craneLib.cargoFmt {
            inherit src;
          };

          nunu-cli-toml-fmt = craneLib.taploFmt {
            src = pkgs.lib.sources.sourceFilesBySuffices src [ ".toml" ];
          };

          # Audit dependencies
          nunu-cli-audit = craneLib.cargoAudit {
            inherit src advisory-db;
          };

          # Audit licenses
          nunu-cli-deny = craneLib.cargoDeny {
            inherit src;
          };

          # Run tests with cargo-nextest
          nunu-cli-nextest = craneLib.cargoNextest (
            commonArgs
            // {
              inherit cargoArtifacts;
              partitions = 1;
              partitionType = "count";
            }
          );
        };

        packages =
          {
            default = nunu-cli;

            # Platform-specific release artifacts
            release-artifacts =
              if pkgs.stdenv.hostPlatform.isLinux then
                # On Linux: build static Linux binary + Windows binary
                pkgs.stdenv.mkDerivation {
                  name = "nunu-cli-release";

                  buildInputs = [
                    nunu-cli-linux-musl
                    nunu-cli-windows
                  ];

                  unpackPhase = "true";

                  installPhase = ''
                    mkdir -p $out/bin

                    # Copy static Linux binary
                    cp ${nunu-cli-linux-musl}/bin/nunu-cli $out/bin/nunu-cli

                    # Copy Windows binary
                    cp ${nunu-cli-windows}/bin/nunu-cli.exe $out/bin/nunu-cli.exe
                  '';
                }
              else if pkgs.stdenv.hostPlatform.isAarch64 then
                # On macOS ARM64: build both ARM64 and x86_64
                pkgs.stdenv.mkDerivation {
                  name = "nunu-cli-release";

                  buildInputs = [
                    nunu-cli
                    nunu-cli-macos-x86_64
                  ];

                  unpackPhase = "true";

                  installPhase = ''
                    mkdir -p $out/bin

                    # Copy ARM64 binary
                    cp ${nunu-cli}/bin/nunu-cli $out/bin/nunu-cli-arm64

                    # Copy x86_64 binary
                    cp ${nunu-cli-macos-x86_64}/bin/nunu-cli $out/bin/nunu-cli-x86_64
                  '';
                }
              else
                # On macOS x86_64: just build native x86_64 binary
                pkgs.stdenv.mkDerivation {
                  name = "nunu-cli-release";

                  buildInputs = [ nunu-cli ];

                  unpackPhase = "true";

                  installPhase = ''
                    mkdir -p $out/bin

                    # Copy native x86_64 binary
                    cp ${nunu-cli}/bin/nunu-cli $out/bin/nunu-cli-x86_64
                  '';
                };
          }
          // scripts
          // lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
            # These packages only available on Linux
            linux-musl = nunu-cli-linux-musl;
            windows = nunu-cli-windows;
          }
          // lib.optionalAttrs (pkgs.stdenv.hostPlatform.isDarwin && pkgs.stdenv.hostPlatform.isAarch64) {
            # Cross-compilation from ARM64 to x86_64 macOS
            macos-x86_64 = nunu-cli-macos-x86_64;
          };

        apps.default = flake-utils.lib.mkApp {
          drv = nunu-cli;
        };

        devShells.default = craneLib.devShell {
          # Inherit inputs from checks.
          checks = self.checks.${system};

          # Extra inputs can be added here; cargo and rustc are provided by default.
          packages = with pkgs; [
            just
            pre-commit
            cargo-release
            convco
            nodejs_24
          ];

          shellHook = ''
            pre-commit install > /dev/null
          '';
        };
      }
    );
}
