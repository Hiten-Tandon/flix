{
  description = "The Flix programming language compiler";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      treefmt-nix,
    }:
    let
      # Mill is distributed as a platform-specific native launcher, so only the
      # platforms for which upstream publishes one are supported.
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];

      forAllSystems = nixpkgs.lib.genAttrs systems;

      # Mill version required by .mill-version. The native artifacts and their
      # hashes are pinned here rather than following nixpkgs' `mill`, so the
      # build always uses the version the project expects.
      millVersion = "1.1.5";
      millSources = {
        x86_64-linux = {
          suffix = "native-linux-amd64";
          hash = "sha256-JaDi2QiKz85vYzGYiCrn2Gp3lXs9dXokT/KoX0/eT5c=";
        };
        aarch64-linux = {
          suffix = "native-linux-aarch64";
          hash = "sha256-1iClbItYoY5igaONNuyqFaXpA4tn5T1FSyHdj24geVs=";
        };
        aarch64-darwin = {
          suffix = "native-mac-aarch64";
          hash = "sha256-fJ0eqrm1heVOToVxtFV1NGB8/AJ/75lBxkbvx73NaHs=";
        };
      };

      mkMill =
        pkgs: system:
        let
          source = millSources.${system};
        in
        pkgs.mill.overrideAttrs (_old: {
          version = millVersion;
          src = pkgs.fetchurl {
            url = "https://repo1.maven.org/maven2/com/lihaoyi/mill-dist-${source.suffix}/${millVersion}/mill-dist-${source.suffix}-${millVersion}.exe";
            inherit (source) hash;
          };
        });

      # Keep only the source components that influence dependency resolution.
      # This prevents the fixed-output dependency cache from being rebuilt every
      # time a .scala source file changes.
      millBuildFiles =
        src:
        nixpkgs.lib.cleanSourceWith {
          inherit src;
          filter =
            path: _type:
            nixpkgs.lib.elem (nixpkgs.lib.removePrefix (toString src + "/") (toString path)) [
              "build.mill"
              ".mill-version"
              ".mill-jvm-opts"
            ];
        };

      # `flix format` requires a whole project to type-check, so it cannot be
      # used by treefmt directly. This small helper uses the compiler's lexer,
      # parser, and pretty-printer instead, which is what the Flix LSP does.
      mkFlixFmt =
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          flix = self.packages.${system}.flix;
        in
        pkgs.stdenvNoCC.mkDerivation {
          pname = "flix-fmt";
          inherit (flix) version;

          src = ./nix/FlixFmt.scala;

          nativeBuildInputs = [
            pkgs.jdk21
            pkgs.scala_2_13
            pkgs.makeWrapper
          ];

          JAVA_HOME = "${pkgs.jdk21.home}";

          dontUnpack = true;

          buildPhase = ''
            runHook preBuild

            mkdir -p classes
            scalac -cp ${flix}/share/java/flix.jar -d classes $src

            runHook postBuild
          '';

          installPhase = ''
            runHook preInstall

            mkdir -p $out/share/java
            ${pkgs.jdk21}/bin/jar --create --file $out/share/java/flix-fmt.jar -C classes .

            makeWrapper ${pkgs.jdk21}/bin/java $out/bin/flix-fmt \
              --add-flags "-Xss32m -cp $out/share/java/flix-fmt.jar:${flix}/share/java/flix.jar FlixFmt"

            runHook postInstall
          '';
        };

      # Shared treefmt configuration, used by both `nix fmt` and the devShell.
      mkTreefmt =
        pkgs: flixFmt:
        (treefmt-nix.lib.evalModule pkgs {
          projectRootFile = "flake.nix";

          programs = {
            nixfmt.enable = true;
            scalafmt.enable = true;
            shfmt.enable = true;
            taplo.enable = true;
            mdformat.enable = true;
            yamlfmt.enable = true;
            google-java-format.enable = true;
          };

          settings = {
            # scalafmt already covers *.scala and *.sbt; also format the Mill
            # build file, which is ordinary Scala despite its extension.
            formatter.scalafmt.includes = [
              "*.sc"
              "*.mill"
            ];

            # Keep the existing Markdown line wrapping rather than reflowing it.
            formatter.mdformat.options = [
              "--wrap"
              "keep"
              "--end-of-line"
              "lf"
            ];

            # Format Flix sources with the compiler's own pretty-printer.
            formatter.flix = {
              command = "${flixFmt}/bin/flix-fmt";
              includes = [ "*.flix" ];
            };
          };
        }).config.build.wrapper;

      # Only the files the Mill build actually consumes. Changing docs, tests,
      # or flake files therefore does not invalidate an already-built Flix.
      flixSource = nixpkgs.lib.cleanSourceWith {
        src = ./.;
        filter =
          path: _type:
          let
            rel = nixpkgs.lib.removePrefix (toString ./. + "/") (toString path);
          in
          rel == ""
          || nixpkgs.lib.elem rel [
            "build.mill"
            "mill"
            "mill.bat"
            ".mill-version"
            ".mill-jvm-opts"
            "main"
            "main/src"
            "main/test"
          ]
          || nixpkgs.lib.hasPrefix "main/" rel;
      };
    in
    {
      packages = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          lib = pkgs.lib;

          jdk = pkgs.jdk21;
          mill = mkMill pkgs system;

          # Fixed-output derivation: allowed to use the network, produces a
          # read-only cache of every artifact Mill/Coursier need. The real
          # build below restores this cache and runs fully offline.
          #
          # When dependencies in build.mill change, rebuild with
          # `nix build .#millDeps` and update `outputHash` to the reported hash.
          millDeps = pkgs.stdenvNoCC.mkDerivation {
            pname = "flix-mill-deps";
            version = millVersion;

            src = millBuildFiles ./.;

            nativeBuildInputs = [
              mill
              jdk
            ];

            outputHashMode = "recursive";
            outputHashAlgo = "sha256";
            outputHash = "sha256-h1tqEq+42r1QHA5SjExrpu+3CjBctfo51eZUL4R6shE=";

            buildPhase = ''
              runHook preBuild

              export HOME="$TMPDIR/home"
              export COURSIER_CACHE="$TMPDIR/coursier"
              mkdir -p "$HOME" main/src/resources

              # Mill 1.1.x otherwise downloads its own JVM. Use the JDK from
              # PATH (provided by the wrapped `mill` above) instead.
              echo system > .mill-jvm-version

              # These tasks download every Maven artifact needed to compile and
              # assemble Flix, including the Scala compiler, the Zinc compiler
              # bridge, and Mill's own build-script and worker dependencies.
              # There are no Scala sources here, so this is purely resolution.
              mill -Duser.home="$HOME" --no-server flix.compileClasspath
              mill -Duser.home="$HOME" --no-server flix.scalaCompilerClasspath
              mill -Duser.home="$HOME" --no-server flix.scalaCompilerBridge
              mill -Duser.home="$HOME" --no-server flix.assembly

              runHook postBuild
            '';

            installPhase = ''
              runHook preInstall

              mkdir -p "$out"
              cp -r "$COURSIER_CACHE" "$out/coursier"

              # Mill may also populate its own cache (e.g. JLine natives).
              if [ -d "$HOME/.cache" ]; then
                cp -r "$HOME/.cache" "$out/home-cache"
              fi

              runHook postInstall
            '';
          };

          flix = pkgs.stdenvNoCC.mkDerivation {
            pname = "flix";
            # Keep in sync with main/src/ca/uwaterloo/flix/api/Version.scala.
            version = "0.81.0";

            src = flixSource;

            nativeBuildInputs = [
              mill
              jdk
              pkgs.makeWrapper
            ];

            buildPhase = ''
              runHook preBuild

              export HOME="$TMPDIR/home"
              export COURSIER_CACHE="$TMPDIR/coursier"
              mkdir -p "$HOME"

              # Mill 1.1.x otherwise downloads its own JVM.
              echo system > .mill-jvm-version

              cp -r ${millDeps}/coursier "$COURSIER_CACHE"
              chmod -R u+w "$COURSIER_CACHE"

              if [ -d ${millDeps}/home-cache ]; then
                cp -r ${millDeps}/home-cache "$HOME/.cache"
                chmod -R u+w "$HOME/.cache"
              fi

              # The dependency cache above makes this work without network
              # access (Nix's sandbox has none).
              mill -Duser.home="$HOME" --no-server flix.assembly

              runHook postBuild
            '';

            installPhase = ''
              runHook preInstall

              install -Dm644 out/flix/assembly.dest/out.jar "$out/share/java/flix.jar"

              makeWrapper ${jdk}/bin/java "$out/bin/flix" \
                --add-flags "-jar $out/share/java/flix.jar" \
                --set JAVA_HOME "${jdk.home}"

              runHook postInstall
            '';

            meta = {
              description = "The Flix programming language compiler";
              homepage = "https://flix.dev";
              license = lib.licenses.asl20;
              mainProgram = "flix";
              platforms = systems;
            };
          };
        in
        {
          inherit flix;
          default = flix;
          # Exposed for debugging/updating the dependency cache.
          inherit millDeps;
        }
      );

      apps = forAllSystems (system: {
        default = {
          type = "app";
          program = "${self.packages.${system}.flix}/bin/flix";
        };
      });

      # `nix fmt`
      formatter = forAllSystems (system: mkTreefmt nixpkgs.legacyPackages.${system} (mkFlixFmt system));

      devShells = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          treefmt = mkTreefmt pkgs (mkFlixFmt system);
        in
        {
          default = pkgs.mkShell {
            packages = [
              # Build toolchain.
              (mkMill pkgs system)
              pkgs.jdk21
              pkgs.coursier
              pkgs.vscodium

              # Language servers.
              pkgs.metals # Scala
              pkgs.jdt-language-server # Java
              pkgs.nixd # Nix
              pkgs.taplo # TOML (also an LSP)
              pkgs.marksman # Markdown
              pkgs.bash-language-server # Shell
              pkgs.yaml-language-server # YAML

              # The Flix compiler itself, which provides `flix lsp` and
              # `flix format` for .flix sources.
              self.packages.${system}.flix

              # Formatters (also used by treefmt below). Run `nix fmt` when you
              # want to format the tree; the devShell installs the tools so they
              # can also be invoked directly.
              treefmt
              pkgs.nixfmt
              pkgs.scalafmt
              pkgs.shfmt
              pkgs.taplo
              pkgs.mdformat
              pkgs.yamlfmt
              pkgs.google-java-format
              pkgs.shellcheck
              (mkFlixFmt system) # Flix sources (also used by treefmt)
            ];

            JAVA_HOME = "${pkgs.jdk21.home}";

            shellHook = ''
              if [ ! -e .mill-jvm-version ] && [ -e build.mill ]; then
                echo "flix: Mill 1.1.x otherwise downloads its own JDK on first use." >&2
                echo "flix: To use this shell's JDK 21 instead, run: echo system > .mill-jvm-version" >&2
              fi

              echo "flix devShell: run 'nix fmt' to format the tree, or 'treefmt -f flix' for Flix sources only." >&2
            '';
          };
        }
      );
    };
}
