{
  description = "scratch: a throwaway Rust scratchpad. rustc, clippy and rust-analyzer on a file in tmpfs, gone when you close it.";

  inputs = {
    # Same channel as paulgsc/dotfiles, so the shell shares its store paths.
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = {
    self,
    nixpkgs,
    rust-overlay,
  }: let
    systems = ["x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin"];
    forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f system);
    perSystem = system: let
      pkgs = import nixpkgs {
        inherit system;
        overlays = [rust-overlay.overlays.default];
      };

      # Stable, pinned by flake.lock (`nix flake update rust-overlay` moves it).
      # rust-src is what rust-analyzer reads std from; see scratch.sh.
      toolchain = pkgs.rust-bin.stable.latest.minimal.override {
        extensions = ["clippy" "rustfmt" "rust-analyzer" "rust-src"];
      };

      scratch = pkgs.writeShellApplication {
        name = "scratch";
        # tmux is deliberately not here: `scratch` uses the tmux you are
        # already inside, and falls back to vim alone without one.
        runtimeInputs = [
          toolchain
          pkgs.stdenv.cc # the linker rustc calls (`cc`)
          pkgs.watchexec
          pkgs.coreutils
          pkgs.findutils
          pkgs.diffutils
        ];
        text = builtins.readFile ./scratch.sh;
      };

      shell = pkgs.mkShell {
        packages = [toolchain pkgs.stdenv.cc pkgs.watchexec scratch];
      };
    in {
      packages = {
        inherit scratch;
        default = scratch;
      };
      devShells = {
        scratchpad = shell;
        default = shell;
      };
      checks.scratch = pkgs.runCommand "scratch-smoke" {nativeBuildInputs = [scratch pkgs.jq];} ''
        export HOME=$TMPDIR XDG_RUNTIME_DIR=$TMPDIR
        printf 'fn main() { println!("ok {}", 6 * 7); }\n' > hello.rs
        scratch run hello.rs | tee out
        grep -q 'ok 42' out

        # `keep` keeps: an existing main.rs is opened as it is, and nothing is deleted.
        export SCRATCH_EDITOR=true
        scratch keep kept
        grep -q 'fn main' kept/main.rs
        echo '// mine' > kept/main.rs
        scratch keep kept
        [ "$(cat kept/main.rs)" = '// mine' ]
        # Any folder's name, and no file of theirs touched.
        odd='a "b\c'; mkdir "$odd"; echo mine > "$odd/rust-project.json.new"
        scratch keep "$odd"
        [ "$(jq -r '.crates[0].root_module' "$odd/rust-project.json")" = "$PWD/$odd/main.rs" ]
        [ "$(cat "$odd/rust-project.json.new")" = mine ]
        [ -z "$(find "$odd" -name '.rust-project*')" ]
        mkdir own; echo mine > own/rust-project.json
        if scratch keep own; then exit 1; fi
        [ "$(ls own; cat own/rust-project.json)" = "$(printf 'rust-project.json\nmine')" ]
        # A program that never ends goes when `scratch run` is told to stop.
        printf 'fn main() { println!("up"); loop { std::thread::sleep(std::time::Duration::from_secs(1)); } }\n' > forever.rs
        scratch run forever.rs > up & run=$!
        for _ in $(seq 100); do grep -q up up && break; sleep 0.1; done
        grep -q up up
        kill -TERM $run; wait $run || true
        # The builder sees only its own processes. Each is named by its command's path.
        for p in /proc/[0-9]*; do
          case "$(tr '\0' ' ' 2>/dev/null < $p/cmdline)" in */scratch.*/bin\ *) echo "still running: $p"; exit 1 ;; esac
        done
        touch $out
      '';

      formatter = pkgs.alejandra;
    };
    each = attr: forAllSystems (system: (perSystem system).${attr});
  in {
    packages = each "packages";
    devShells = each "devShells";
    checks = each "checks";
    formatter = each "formatter";
  };
}
