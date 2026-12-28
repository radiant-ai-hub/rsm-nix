{
  description = "RSM-MSBA host-native computing environment (Nix flake)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs = { self, nixpkgs, ... }:
    let
      systems = [
        "aarch64-darwin"
        "x86_64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];

      forAllSystems = f:
        nixpkgs.lib.genAttrs systems (system:
          f (import nixpkgs {
            inherit system;
            config.allowUnfree = true;
          }));

      # --- Quarto pinned to a single version across all platforms ----------
      # Keeping every student on the same Quarto build is the whole point, so
      # we fetch the official release rather than tracking nixpkgs' version.
      quartoVersion = "1.9.13";
      quartoSources = {
        aarch64-linux = {
          kind = "deb";
          file = "quarto-${quartoVersion}-linux-arm64.deb";
          hash = "sha256-cLZN/KWynNPy94ujLRSnmfox2Yey1WTvO69+dTywn/U=";
        };
        x86_64-linux = {
          kind = "deb";
          file = "quarto-${quartoVersion}-linux-amd64.deb";
          hash = "sha256-NsKQGDqnDP0IaBrLh4cXKU6gPg67Skk/LsPLQoSxa88=";
        };
        aarch64-darwin = {
          kind = "tgz";
          file = "quarto-${quartoVersion}-macos.tar.gz";
          hash = "sha256-549b0qqJ11eqohurEIjV5frYb4Ibev4IWCfscqc30Pk=";
        };
        x86_64-darwin = {
          kind = "tgz";
          file = "quarto-${quartoVersion}-macos.tar.gz";
          hash = "sha256-549b0qqJ11eqohurEIjV5frYb4Ibev4IWCfscqc30Pk=";
        };
      };

      mkQuarto = pkgs:
        let
          system = pkgs.stdenv.hostPlatform.system;
          src = quartoSources.${system};
          url = "https://github.com/quarto-dev/quarto-cli/releases/download/v${quartoVersion}/${src.file}";
          fetched = pkgs.fetchurl { inherit url; hash = src.hash; };
        in
        if src.kind == "deb" then
          pkgs.stdenvNoCC.mkDerivation {
            pname = "quarto-bin";
            version = quartoVersion;
            src = fetched;
            nativeBuildInputs = [ pkgs.autoPatchelfHook pkgs.dpkg ];
            buildInputs = [
              pkgs.curl
              pkgs.openssl
              pkgs.stdenv.cc.cc.lib
              pkgs.zlib
            ];
            unpackPhase = ''dpkg-deb -x "$src" .'';
            installPhase = ''
              runHook preInstall
              mkdir -p "$out/opt" "$out/bin"
              cp -a opt/quarto "$out/opt/quarto"
              ln -s "$out/opt/quarto/bin/quarto" "$out/bin/quarto"
              runHook postInstall
            '';
          }
        else
          # macOS: the release tarball ships native Mach-O binaries (incl. a
          # bundled deno), so no patching is required.
          pkgs.stdenvNoCC.mkDerivation {
            pname = "quarto-bin";
            version = quartoVersion;
            src = fetched;
            sourceRoot = ".";
            installPhase = ''
              runHook preInstall
              mkdir -p "$out/opt" "$out/bin"
              qbin="$(find . -type f -path '*/bin/quarto' -print -quit)"
              if [ -z "$qbin" ]; then
                echo "could not locate bin/quarto in the Quarto tarball" >&2
                exit 1
              fi
              qroot="$(dirname "$(dirname "$qbin")")"
              cp -a "$qroot" "$out/opt/quarto"
              chmod +x "$out/opt/quarto/bin/quarto"
              ln -s "$out/opt/quarto/bin/quarto" "$out/bin/quarto"
              runHook postInstall
            '';
          };

      claudeCodeVersion = "2.1.251";

      mkClaudeCodeNative = pkgs:
        let
          system = pkgs.stdenv.hostPlatform.system;
        in
        if system != "x86_64-linux" then
          throw "rsm managed Claude Code is currently packaged only for x86_64-linux"
        else
          pkgs.stdenvNoCC.mkDerivation {
            pname = "claude-code-bin";
            version = claudeCodeVersion;
            src = pkgs.fetchurl {
              url = "https://registry.npmjs.org/@anthropic-ai/claude-code-linux-x64/-/claude-code-linux-x64-${claudeCodeVersion}.tgz";
              hash = "sha256-fi1tE7rM1kzS2ah4FkOuI6SNsAmtdG0d8M/sONXtCkQ=";
            };
            nativeBuildInputs = [ pkgs.patchelf ];
            dontConfigure = true;
            dontBuild = true;
            unpackPhase = ''
              runHook preUnpack
              tar -xzf "$src" --strip-components=1
              runHook postUnpack
            '';
            installPhase = ''
              runHook preInstall
              install -Dm0755 claude "$out/bin/claude-code-real"
              patchelf \
                --set-interpreter "${pkgs.glibc}/lib/ld-linux-x86-64.so.2" \
                --set-rpath "${pkgs.lib.makeLibraryPath [ pkgs.glibc ]}" \
                "$out/bin/claude-code-real"
              runHook postInstall
            '';
          };

      mkRsmClaude = pkgs:
        let
          claudeCode = mkClaudeCodeNative pkgs;
          emptyHome = pkgs.runCommand "rsm-claude-empty-home" { } ''
            mkdir -p "$out/rsm-msba"
          '';
        in
        pkgs.writeShellApplication {
          name = "claude";
          runtimeInputs = with pkgs; [
            bubblewrap
            coreutils
            getent
            glibc.bin
            gnugrep
            gnused
            bash
            cacert
          ];
          excludeShellChecks = [ "SC2016" ];
          text = ''
            set -euo pipefail

            fail() {
              printf 'claude: %s\n' "$*" >&2
              exit 126
            }

            user="$(id -un)"
            uid="$(id -u)"
            [ "$uid" != "0" ] || fail "managed RSM Claude is for non-root users"

            home="$(getent passwd "$user" | cut -d: -f6)"
            [ -n "$home" ] || fail "could not resolve home for $user"
            case "$home" in
              /home/*) ;;
              *) fail "managed RSM Claude expects a /home/<user> home; got $home" ;;
            esac

            if id -nG "$user" 2>/dev/null | tr ' ' '\n' | grep -qx rds_managed; then
              exec bwrap \
                --dev-bind / / \
                --tmpfs /etc/claude-code \
                --tmpfs /etc/codex \
                --unsetenv RSM_SERVER_MANAGED_CLAUDE \
                --unsetenv RSM_FLAKE \
                --unsetenv RSM_WORKSPACE \
                --unsetenv RSMBASE \
                --unsetenv RSM_UV_ENV \
                --unsetenv NPM_CONFIG_PREFIX \
                --unsetenv NPM_CONFIG_CACHE \
                --unsetenv CLAUDE_CONFIG_DIR \
                --unsetenv CLAUDE_PROJECTS_DIR \
                ${claudeCode}/bin/claude-code-real "$@"
            fi

            workspace="$home/rsm-msba"
            [ -d "$workspace" ] || fail "create the workspace first: run rsm-msba from $home on sc1"

            workspace_real="$(realpath -e "$workspace" 2>/dev/null || true)"
            [ -n "$workspace_real" ] || fail "could not resolve $workspace"
            [ "$workspace_real" = "$workspace" ] || fail "$workspace must be a real directory, not a symlink"

            cwd="$(pwd -P)"
            case "$cwd" in
              "$workspace"|"$workspace"/*) ;;
              *) fail "run managed Claude from $workspace or a subdirectory; current directory is $cwd" ;;
            esac

            rsm_flake_src="''${RSM_FLAKE:-/opt/rsm-nix}"
            if [ ! -e "$rsm_flake_src/flake.nix" ] && [ -e "$home/rsm-nix/flake.nix" ]; then
              rsm_flake_src="$home/rsm-nix"
            fi
            if [ -e "$rsm_flake_src/flake.nix" ]; then
              rsm_flake_src="$(realpath -e "$rsm_flake_src")"
            fi

            claude_home="$workspace/.rsm-msba/claude"
            claude_projects="$claude_home/projects"
            tmpdir="$workspace/.rsm-msba/tmp"
            sandbox_flake="$workspace/.rsm-msba/rsm-nix"
            mkdir -p "$claude_projects" "$tmpdir" "$sandbox_flake"
            chmod 700 "$workspace/.rsm-msba" "$claude_home" "$claude_projects" "$tmpdir" 2>/dev/null || true

            args=(
              --die-with-parent
              --new-session
              --unshare-pid
              --unshare-ipc
              --unshare-uts
              --proc /proc
              --dev /dev
              --tmpfs /tmp
              --dir /bin
              --symlink ${pkgs.bash}/bin/sh /bin/sh
              --symlink ${pkgs.bash}/bin/bash /bin/bash
              --dir /usr
              --dir /usr/bin
              --ro-bind ${pkgs.coreutils}/bin/env /usr/bin/env
              --dir /etc
              --ro-bind-try /etc/passwd /etc/passwd
              --ro-bind-try /etc/group /etc/group
              --ro-bind-try /etc/nsswitch.conf /etc/nsswitch.conf
              --ro-bind-try /etc/hosts /etc/hosts
              --ro-bind-try /etc/resolv.conf /etc/resolv.conf
              --ro-bind-try /etc/services /etc/services
              --ro-bind-try /etc/protocols /etc/protocols
              --ro-bind-try /etc/claude-code /etc/claude-code
              --dir /run
              --ro-bind-try /run/opengl-driver /run/opengl-driver
              --dir /var
              --tmpfs /var/tmp
              --dir /nix
              --ro-bind /nix/store /nix/store
              --dir /home
              --ro-bind ${emptyHome} "$home"
              --bind "$workspace_real" "$workspace"
            )

            if [ -e "$rsm_flake_src/flake.nix" ]; then
              args+=(--ro-bind "$rsm_flake_src" "$sandbox_flake")
            fi

            safe_path=""
            old_ifs="$IFS"
            IFS=:
            for path_entry in ''${PATH:-}; do
              [ -n "$path_entry" ] || continue
              case "$path_entry" in
                "$workspace/.rsm-msba/npm/bin"|*nodejs*|*/node_modules/*|/run/current-system/sw/bin) continue ;;
              esac
              if [ -x "$path_entry/codex" ] || [ -x "$path_entry/npm" ] || [ -x "$path_entry/npx" ] || [ -x "$path_entry/node" ] || [ -x "$path_entry/nix" ]; then
                continue
              fi
              safe_path="''${safe_path:+$safe_path:}$path_entry"
            done
            IFS="$old_ifs"
            if [ -z "$safe_path" ]; then
              safe_path="${pkgs.coreutils}/bin:${pkgs.gnugrep}/bin:${pkgs.gnused}/bin:${pkgs.bash}/bin"
            fi

            common_env=(
              --chdir "$cwd"
              --setenv HOME "$home"
              --setenv USER "$user"
              --setenv LOGNAME "$user"
              --setenv SHELL "${pkgs.bash}/bin/bash"
              --setenv PATH "$safe_path"
              --setenv RSM_SERVER_MANAGED_CLAUDE "1"
              --setenv RSM_FLAKE "$sandbox_flake"
              --setenv RSM_WORKSPACE "$workspace"
              --setenv RSMBASE "$workspace/.rsm-msba"
              --setenv RSM_UV_ENV "$workspace/.rsm-msba/envs/nix-uv"
              --setenv NPM_CONFIG_PREFIX "$workspace/.rsm-msba/npm"
              --setenv NPM_CONFIG_CACHE "$workspace/.rsm-msba/npm-cache"
              --setenv CLAUDE_CONFIG_DIR "$claude_home"
              --setenv CLAUDE_PROJECTS_DIR "$claude_projects"
              --setenv TMPDIR "$tmpdir"
              --setenv SSL_CERT_FILE "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
              --setenv NIX_SSL_CERT_FILE "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
            )

            if [ -n "''${RSM_CLAUDE_BOUNDARY_PROBE:-}" ]; then
              probe='set -euo pipefail
                test -d "$RSM_WORKSPACE"
                test -w "$RSM_WORKSPACE"
                test -d "$RSM_FLAKE"
                test ! -e "$HOME/.ssh"
                test ! -e /home/vnijs
                test ! -e /srv
                test ! -e /mnt
                test ! -e /etc/nixos
                test ! -e /run/current-system
                test ! -e /nix/var
                for tool in codex npm npx node nix; do
                  if command -v "$tool" >/dev/null 2>&1; then
                    echo "$tool is visible inside managed Claude sandbox" >&2
                    exit 1
                  fi
                done
                touch "$TMPDIR/rsm-claude-boundary-write"
                if touch "$HOME/rsm-claude-outside-workspace" 2>/dev/null; then
                  echo "home outside workspace is writable" >&2
                  exit 1
                fi
                echo "rsm-claude boundary: OK"'
              exec bwrap "''${args[@]}" "''${common_env[@]}" ${pkgs.bash}/bin/bash -lc "$probe"
            fi

            exec bwrap "''${args[@]}" "''${common_env[@]}" ${claudeCode}/bin/claude-code-real "$@"
          '';
        };

      mkRsmCodex = pkgs:
        pkgs.writeShellApplication {
          name = "codex";
          runtimeInputs = with pkgs; [
            bubblewrap
            coreutils
            gnugrep
          ];
          text = ''
            set -euo pipefail

            fail() {
              printf 'codex: %s\n' "$*" >&2
              exit 126
            }

            user="$(id -un)"
            uid="$(id -u)"
            [ "$uid" != "0" ] || fail "use a non-root administrator account"

            if id -nG "$user" 2>/dev/null | tr ' ' '\n' | grep -qx rds_managed; then
              exec bwrap \
                --dev-bind / / \
                --tmpfs /etc/codex \
                --tmpfs /etc/claude-code \
                --unsetenv RSM_SERVER_MANAGED_CLAUDE \
                --unsetenv RSM_FLAKE \
                --unsetenv RSM_WORKSPACE \
                --unsetenv RSMBASE \
                --unsetenv RSM_UV_ENV \
                --unsetenv NPM_CONFIG_PREFIX \
                --unsetenv NPM_CONFIG_CACHE \
                ${pkgs.codex}/bin/codex "$@"
            fi

            fail "Codex is available only to rds_managed administrators on this shared server"
          '';
        };

      mkRsmClaudeBoundaryCheck = pkgs:
        let
          rsmClaude = mkRsmClaude pkgs;
        in
        pkgs.writeShellApplication {
          name = "rsm-claude-boundary-check";
          runtimeInputs = [ rsmClaude pkgs.coreutils ];
          text = ''
            set -euo pipefail
            cd "$HOME/rsm-msba"
            RSM_CLAUDE_BOUNDARY_PROBE=1 exec claude
          '';
        };

      # --- rsm-* helper commands ------------------------------------------
      # Each command is the shared env header (bin/rsm-env.sh) prepended to the
      # specific script body, wrapped so its runtime tools are always on PATH.
      rsmEnvHeader = builtins.readFile ./bin/rsm-env.sh;

      # Native runtime + build environment for the uv-installed Python wheels.
      # Applied wherever rsm-* commands run — the dev shell, direnv, or `nix run`
      # — so behaviour is identical on a laptop, in WSL, and on the server.
      #
      #  * Linux runtime: the uv env uses the Nix CPython, whose loader does not
      #    search system lib dirs, so manylinux wheels (numpy, xgboost, ...) need
      #    libstdc++/libgomp/zlib on LD_LIBRARY_PATH on EVERY Linux, not just NixOS.
      #  * Linux build: some deps ship no aarch64 wheel (scikit-misc, pulled in by
      #    pyrsm) and are compiled from source on Windows-ARM/WSL + ARM Linux.
      #    Point pkg-config at the Nix CPython so meson uses its Python headers
      #    instead of a stray system python (an incomplete /usr python3.14-dev
      #    otherwise hijacks the build and fails it).
      #  * macOS runtime: the xgboost wheel links @rpath/libomp.dylib but only
      #    searches Homebrew paths; expose the Nix OpenMP runtime as a fallback so
      #    xgboost imports without `brew install libomp`.
      nativeEnvHook = pkgs:
        pkgs.lib.optionalString pkgs.stdenv.isLinux ''
          export LD_LIBRARY_PATH="${pkgs.lib.makeLibraryPath [ pkgs.stdenv.cc.cc.lib pkgs.zlib ]}''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
          export PKG_CONFIG_PATH="${pkgs.python313}/lib/pkgconfig''${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
        '' + pkgs.lib.optionalString pkgs.stdenv.isDarwin ''
          # RSM_OMP_LIBDIR is a SIP-SAFE twin of the OpenMP path below. macOS SIP
          # strips every DYLD_* var from the environment a protected shell (the
          # default /bin/zsh) hands to its children, so DYLD_FALLBACK_LIBRARY_PATH
          # is gone before python starts in a TERMINAL -- xgboost then can't find
          # libomp there even though it works in a kernel. A var not named DYLD_*
          # survives that hop, so the sitecustomize preload (shell/rsm-sitecustomize.py,
          # installed on PYTHONPATH by rsm-setup) reads this to load libomp by path.
          export RSM_OMP_LIBDIR="${pkgs.lib.makeLibraryPath [ pkgs.llvmPackages.openmp ]}"
          export DYLD_FALLBACK_LIBRARY_PATH="$RSM_OMP_LIBDIR''${DYLD_FALLBACK_LIBRARY_PATH:+:$DYLD_FALLBACK_LIBRARY_PATH}"
        '';

      mkRsmScripts = pkgs:
        let
          mk = name: runtimeInputs: pkgs.writeShellApplication {
            inherit name runtimeInputs;
            excludeShellChecks = [ "SC1090" "SC1091" "SC2164" ];
            text = rsmEnvHeader + "\n" + nativeEnvHook pkgs + builtins.readFile (./bin + "/${name}");
          };
          # On Linux, deps without an aarch64 wheel (scikit-misc) are compiled
          # from source, so rsm-python-sync needs a C/Fortran toolchain +
          # pkg-config on PATH. gfortran's wrapper bundles cc/gcc/g++ too.
          pythonSync = mk "rsm-python-sync"
            ([ pkgs.uv pkgs.python313 pkgs.coreutils pkgs.git ]
              ++ pkgs.lib.optionals pkgs.stdenv.isLinux [ pkgs.gfortran pkgs.pkg-config ]);
          pgInit = mk "rsm-pg-init" [ pkgs.postgresql_16 pkgs.coreutils ];

          # `uv`, wrapped in a guard that refuses to let a project command
          # rewrite the SHARED nix-uv environment. Shadows pkgs.uv on the
          # dev-shell PATH; RSM_REAL_UV points at the unwrapped binary, so the
          # wrapper can never recurse into itself. See bin/uv for the reasoning.
          uvGuarded = pkgs.writeShellApplication {
            name = "uv";
            runtimeInputs = [ pkgs.coreutils ];
            excludeShellChecks = [ "SC1090" "SC1091" "SC2164" ];
            text = rsmEnvHeader + "\n" + nativeEnvHook pkgs
              + "RSM_REAL_UV=\"${pkgs.uv}/bin/uv\"\n"
              + builtins.readFile ./bin/uv;
          };

          # Assembled oh-my-zsh + powerlevel10k + plugins for the rsm-msba ZDOTDIR
          # (installed into the workspace by rsm-setup). Built from nixpkgs, so
          # there is no per-user cloning from GitHub.
          # The current nixpkgs gitstatus fork fails to compile with macOS's
          # newer Clang: __atomic_store expects a void** for this payload.
          # Patch only the Darwin theme dependency until nixpkgs carries it.
          gitstatusLibDarwin = pkgs.gitstatus.romkatv_libgit2.overrideAttrs (old: {
            postPatch = (old.postPatch or "") + ''
              substituteInPlace src/config_file.c \
                --replace-fail '__atomic_store(&entry->payload, &entries, __ATOMIC_RELAXED);' \
                  '__atomic_store(&entry->payload, (void **)&entries, __ATOMIC_RELAXED);'
            '';
          });
          gitstatusDarwin = pkgs.gitstatus.overrideAttrs (old: {
            buildInputs = [ gitstatusLibDarwin ] ++ builtins.tail old.buildInputs;
          });
          zshPowerlevel10k =
            if pkgs.stdenv.hostPlatform.isDarwin then
              pkgs.zsh-powerlevel10k.override { gitstatus = gitstatusDarwin; }
            else
              pkgs.zsh-powerlevel10k;
          zshOmz = pkgs.runCommand "rsm-zsh-omz" { } ''
            mkdir -p "$out"
            cp -r ${pkgs.oh-my-zsh}/share/oh-my-zsh "$out/.oh-my-zsh"
            chmod -R u+w "$out/.oh-my-zsh"
            mkdir -p "$out/.oh-my-zsh/custom/themes" "$out/plugins"
            ln -s ${zshPowerlevel10k}/share/zsh-powerlevel10k "$out/.oh-my-zsh/custom/themes/powerlevel10k"
            ln -s ${pkgs.zsh-autosuggestions}/share/zsh-autosuggestions "$out/plugins/zsh-autosuggestions"
            ln -s ${pkgs.zsh-syntax-highlighting}/share/zsh-syntax-highlighting "$out/plugins/zsh-syntax-highlighting"
          '';

          # macOS: a copy of the Nix OpenMP runtime whose install name is rewritten
          # to `@rpath/libomp.dylib` (+ ad-hoc re-signed). The xgboost/lightgbm
          # wheels dlopen `@rpath/libomp.dylib`; once THIS copy is preloaded (by
          # the sitecustomize on PYTHONPATH) it is resident under exactly that name,
          # so their dlopen reuses it -- no Homebrew libomp, no DYLD_* (which macOS
          # SIP strips in a terminal). The stock Nix libomp cannot do this: its
          # install name is its absolute /nix/store path, which never matches an
          # `@rpath/libomp.dylib` request. Built here so students need no Xcode CLT.
          ompRpath =
            if pkgs.stdenv.isDarwin then
              pkgs.runCommand "rsm-libomp-rpath"
                { nativeBuildInputs = [ pkgs.darwin.cctools pkgs.darwin.sigtool ]; }
                ''
                  mkdir -p "$out/lib"
                  cp ${pkgs.llvmPackages.openmp}/lib/libomp.dylib "$out/lib/libomp.dylib"
                  chmod u+w "$out/lib/libomp.dylib"
                  install_name_tool -id @rpath/libomp.dylib "$out/lib/libomp.dylib"
                  codesign -f -s - "$out/lib/libomp.dylib"
                ''
            else null;
        in
        rec {
          rsm-python-sync = pythonSync;
          rsm-pg-init = pgInit;
          # Named `uv` on purpose: it REPLACES pkgs.uv on the dev-shell PATH.
          # pkgs.uv is deliberately absent from corePackages below so this one
          # cannot be shadowed by the unwrapped binary.
          uv = uvGuarded;
          # rsm-setup is built directly (not via mk) so it can carry the paths to
          # the assembled zsh assets + the ZDOTDIR template it installs.
          rsm-setup = pkgs.writeShellApplication {
            name = "rsm-setup";
            runtimeInputs = [ pythonSync pkgs.uv pkgs.python313 pkgs.coreutils pkgs.git rsm-version rsm-vscode-settings rsm-vscode-ext rsm-vscode-keybindings rsm-claude-settings rsm-mkdir rsm-refresh-folders ];
            excludeShellChecks = [ "SC1090" "SC1091" "SC2164" ];
            text = rsmEnvHeader + "\n" + nativeEnvHook pkgs + ''
              export RSM_OMZ_SRC="${zshOmz}"
              export RSM_ZDOTDIR_TEMPLATE="${./shell/zdotdir}"
              export RSM_SKILLS_SRC="${./skills}"
              export RSM_SITECUSTOMIZE_SRC="${./shell/rsm-sitecustomize.py}"
            '' + pkgs.lib.optionalString pkgs.stdenv.isDarwin ''
              export RSM_OMP_RPATH_LIB="${ompRpath}/lib/libomp.dylib"
            '' + builtins.readFile ./bin/rsm-setup;
          };
          # Bootstrap/reset: clone the flake if missing, then rsm-setup. Lives on
          # the server PATH so `rm -rf ~/rsm-msba ~/rsm-nix && rsm-msba` recovers.
          rsm-msba = mk "rsm-msba" [ rsm-setup pkgs.coreutils ];
          # `rsm-update` is a friendlier name for the same idempotent operation
          # (pull the flake, re-sync, refresh shell/examples, update Claude Code
          # to the latest). It sets RSM_CLAUDE_LATEST so Claude is bumped.
          rsm-update = mk "rsm-update" [ rsm-setup pkgs.coreutils ];
          # Enter the optional Spark/Hadoop profile from any folder. Nix loads
          # the larger toolchain only when a Scalable Analytics student asks.
          rsm-scalable = mk "rsm-scalable" [ pkgs.coreutils rsm-mkdir ];
          # rsm-mkdir: the "make a first-class RSM folder anywhere" command
          # (CWD-relative like mkdir; nested via source_up or standalone via
          # `use flake`; multi-path; --venv for an own reproducible venv). Does
          # the per-folder work directly (writes .envrc + .vscode + direnv allow);
          # rsm-clone and rsm-setup call it too.
          rsm-mkdir = mk "rsm-mkdir" [ rsm-vscode-settings rsm-claude-settings pkgs.uv pkgs.direnv pkgs.coreutils ];
          # rsm-refresh-folders: re-apply the managed setup to folders that already
          # exist, so a fix to rsm-mkdir's .envrc template reaches them. rsm-setup
          # calls it; see bin/rsm-refresh-folders.
          rsm-refresh-folders = mk "rsm-refresh-folders" [ rsm-mkdir pkgs.findutils pkgs.gnugrep pkgs.coreutils ];
          # rsm-clone: git clone + make the clone direnv-ready (rsm-mkdir) in one step.
          rsm-clone = mk "rsm-clone" [ pkgs.git rsm-mkdir pkgs.coreutils ];
          # rsm-gpu-init: rsm-mkdir --venv, plus the one decision that folder
          # cannot make for itself -- whether to install the CUDA or the CPU
          # torch wheel. Chosen from the driver, because a CPU wheel on a GPU box
          # fails silently (no error, just is_available() False and ~50x slower).
          rsm-gpu-init = mk "rsm-gpu-init" [ rsm-mkdir pkgs.uv pkgs.coreutils ];
          # Prints the rsm-nix version (the flake's git commit) + platform/python,
          # so it is easy to confirm everyone is on the same environment.
          rsm-version = mk "rsm-version" [ pkgs.git pkgs.coreutils pkgs.gawk ];
          rsm-pg-start = mk "rsm-pg-start" [ pgInit pkgs.postgresql_16 pkgs.coreutils pkgs.gnugrep ];
          rsm-pg-stop = mk "rsm-pg-stop" [ pkgs.postgresql_16 pkgs.coreutils ];
          rsm-pg-status = mk "rsm-pg-status" [ pkgs.postgresql_16 pkgs.coreutils ];
          rsm-pg-psql = mk "rsm-pg-psql" [ pkgs.postgresql_16 ];
          rsm-pgweb = mk "rsm-pgweb" [ pkgs.pgweb pkgs.coreutils ];
          pg = mk "pg" [ rsm-pg-start rsm-pg-stop rsm-pg-status rsm-pg-psql rsm-pgweb rsm-pg-init pkgs.postgresql_16 pkgs.coreutils ];
          # Ensures ~/.ssh/id_ed25519 exists and adds the RSM server to
          # ~/.ssh/config (idempotent). Run by the installers (key) and by
          # `rsm-github` (key + server config); mirrors both to Windows on WSL.
          rsm-ssh-setup = mk "rsm-ssh-setup" [ pkgs.openssh pkgs.git pkgs.gawk pkgs.coreutils ];
          # One-time Git identity + GitHub SSH key setup. Named rsm-github (not
          # `github`) so a browser-opening `github` alias -- oh-my-zsh's
          # web-search plugin, GitHub Desktop -- cannot shadow it (aliases beat
          # PATH). `github` is kept as a thin back-compat wrapper that execs this.
          rsm-github = mk "rsm-github" [ pkgs.git pkgs.openssh pkgs.curl rsm-ssh-setup ];
          github = mk "github" [ rsm-github ];
          # Installs the curated VS Code extensions (vscode/extensions.txt) into
          # the remote `code` is connected to — run from the VS Code WSL/SSH
          # integrated terminal so they land in the remote, not just the laptop.
          rsm-vscode-ext = mk "rsm-vscode-ext" [ pkgs.coreutils ];
          # Writes a folder's .vscode/{settings,extensions,keybindings}.json
          # (interpreter, RSM terminal shell, curated settings). Shared by
          # rsm-setup + rsm-mkdir.
          rsm-vscode-settings = mk "rsm-vscode-settings" [ pkgs.coreutils pkgs.gnused pkgs.gnugrep ];
          # Writes the per-folder Claude Code "agentic engineering" harness
          # (.claude/ {settings,hooks,commands,usage-log} + CLAUDE.md + justfile).
          # Shared by rsm-setup (workspace root) + rsm-mkdir (nested folders);
          # reads curated source from the live flake path $RSM_FLAKE/claude.
          rsm-claude-settings = mk "rsm-claude-settings" [ pkgs.coreutils pkgs.gnused pkgs.gnugrep ];
          # Merges the curated VS Code keybindings (vscode/keybindings.json) into
          # the User keybindings.json. User-scoped (VS Code has no per-workspace
          # keybindings); called by rsm-setup on a laptop only.
          rsm-vscode-keybindings = mk "rsm-vscode-keybindings" [ pkgs.coreutils ];
          # Verifies a project's env: imports each declared dependency and flags
          # anything that fails to load (missing package or missing system lib).
          rsm-project-check = mk "rsm-project-check" [ pkgs.coreutils ];
          # rsm-threads: fzf menu of past Claude Code conversations across every
          # folder (title + folder + date); Enter resumes the thread in its folder.
          rsm-threads = mk "rsm-threads" [ pkgs.jq pkgs.fzf pkgs.coreutils pkgs.findutils pkgs.gnused ];
        };

      mkRsmServerEnv = pkgs:
        let
          system = pkgs.stdenv.hostPlatform.system;
          rsmScripts = mkRsmScripts pkgs;
          quarto = mkQuarto pkgs;
          sparkHadoop = import ./spark-hadoop {
            inherit pkgs;
            python = pkgs.python313;
          };
          gpu = import ./gpu {
            inherit pkgs;
            python = pkgs.python313;
          };
          rsmScriptList = builtins.attrValues rsmScripts;
          basePackages = with pkgs; [
            bashInteractive
            python313
            quarto
            postgresql_16
            pgweb
            duckdb
            git
            git-lfs
            gh
            prettier
            graphviz
            zsh
            eza
            zoxide
            cacert
            coreutils
            gnused
            gnugrep
            which
            just
            jq
            ruff
            sparkHadoop.runner
          ] ++ pkgs.lib.optionals pkgs.stdenv.isLinux [
            pkgs.gfortran
            pkgs.pkg-config
          ] ++ rsmScriptList;
          packages = basePackages ++ pkgs.lib.optionals (system == "x86_64-linux") [
            (mkRsmClaude pkgs)
            (mkRsmClaudeBoundaryCheck pkgs)
          ];
          env = pkgs.buildEnv {
            name = "rsm-server-env";
            paths = packages;
            ignoreCollisions = true;
            pathsToLink = [ "/bin" "/lib" "/share" ];
          };
          hook = pkgs.writeTextFile {
            name = "rsm-server-env-hook";
            destination = "/share/rsm-msba/server-env-hook.sh";
            text = ''
              ${rsmEnvHeader}
              export SSL_CERT_FILE="''${SSL_CERT_FILE:-${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt}"
              export NIX_SSL_CERT_FILE="''${NIX_SSL_CERT_FILE:-$SSL_CERT_FILE}"
            '' + nativeEnvHook pkgs + ''
              export PATH="${env}/bin''${PATH:+:$PATH}"
              ${builtins.readFile ./shell/rsm-shell-hook.sh}
              ${gpu.envHook}
            '';
          };
        in
        {
          inherit env hook packages;
        };
    in
    {
      packages = forAllSystems (pkgs:
        let
          system = pkgs.stdenv.hostPlatform.system;
          rsmScripts = mkRsmScripts pkgs;
          quarto = mkQuarto pkgs;
          sparkHadoop = import ./spark-hadoop {
            inherit pkgs;
            python = pkgs.python313;
          };
          rsmServerEnv = mkRsmServerEnv pkgs;
          serverPackages = pkgs.lib.optionalAttrs (system == "x86_64-linux") {
            claude-code-native = mkClaudeCodeNative pkgs;
            rsm-claude = mkRsmClaude pkgs;
            rsm-codex = mkRsmCodex pkgs;
            rsm-claude-boundary-check = mkRsmClaudeBoundaryCheck pkgs;
          };
        in
        rsmScripts // serverPackages // {
          quarto-bin = quarto;
          spark-hadoop-env = sparkHadoop.sparkHadoopEnv;
          spark-hadoop-proof = sparkHadoop.proof;
          rsm-hdfs = sparkHadoop.hdfsCtl;
          rsm-spark-hadoop = sparkHadoop.runner;
          rsm-spark-kernel-install = sparkHadoop.kernelInstall;
          rsm-server-env = rsmServerEnv.env;
          rsm-server-env-hook = rsmServerEnv.hook;
          default = rsmScripts.rsm-setup;
        } // pkgs.lib.optionalAttrs (system == "x86_64-linux") {
          nixos-scalable-analytics-test = import ./tests/nixos-scalable-analytics.nix {
            inherit pkgs sparkHadoop;
          };
        });

      devShells = forAllSystems (pkgs:
        let
          system = pkgs.stdenv.hostPlatform.system;
          rsmScripts = mkRsmScripts pkgs;
          quarto = mkQuarto pkgs;
          rsmScriptList = builtins.attrValues rsmScripts;

          basePackages = with pkgs; [
            python313
            # NOTE: `uv` is intentionally NOT here. The dev shell gets the
            # guarded wrapper (rsmScripts.uv, appended via rsmScriptList below),
            # which refuses to let a project command rewrite the shared nix-uv
            # env. Adding pkgs.uv back would shadow it and reopen that hole.
            quarto
            postgresql_16
            pgweb
            duckdb # the `duckdb` CLI (the Python `duckdb` package is separate, via uv)
            git
            git-lfs
            gh
            prettier # markdown/JS/JSON formatter (also normalizes rendered docs)
            graphviz
            zsh
            eza # modern `ls` (ls/lsa/lt aliases in the rsm shell)
            zoxide # `z <name>` to jump to folders
            cacert
            coreutils
            gnused
            gnugrep
            which
            just # simple task runner for the per-folder justfile (test/check/review/save/verify)
            jq # JSON processor used by the Claude Code hooks (secret-scan, usage-log)
            ruff # Python linter/formatter used by the Claude Code hooks
          ] ++ pkgs.lib.optionals pkgs.stdenv.isLinux [
            # C/Fortran toolchain for source-built wheels that ship no aarch64
            # wheel (scikit-misc). gfortran's wrapper provides cc/gcc/g++ too.
            pkgs.gfortran
            pkgs.pkg-config
          ] ++ rsmScriptList;

          corePackages = basePackages ++ [
            pkgs.nodejs_22 # Node/npm for laptop installs of Claude Code.
          ];

          serverPackages = basePackages ++ pkgs.lib.optionals (system == "x86_64-linux") [
            (mkRsmClaude pkgs)
            (mkRsmCodex pkgs)
            (mkRsmClaudeBoundaryCheck pkgs)
          ];

          baseHook = ''
            ${rsmEnvHeader}
            export SSL_CERT_FILE="''${SSL_CERT_FILE:-${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt}"
            export NIX_SSL_CERT_FILE="''${NIX_SSL_CERT_FILE:-$SSL_CERT_FILE}"
          '' + nativeEnvHook pkgs + ''
            ${builtins.readFile ./shell/rsm-shell-hook.sh}
          '';

          sparkHadoop = import ./spark-hadoop {
            inherit pkgs;
            # PySpark should drive the uv base env when it exists.
            python = pkgs.python313;
          };

          gpu = import ./gpu {
            inherit pkgs;
            python = pkgs.python313;
          };
        in
        {
          default = pkgs.mkShell {
            packages = corePackages;
            # The GPU hook is in the DEFAULT shell on purpose. It is a no-op
            # without a driver (it only sets RSM_GPU=0), and putting it here
            # means a student on a GPU server gets a working torch.cuda without
            # having to know that a separate shell exists. The gpu devShell
            # below only adds the proof tool.
            shellHook = baseHook + gpu.envHook;
          };

          server = pkgs.mkShell {
            packages = serverPackages;
            shellHook = baseHook + gpu.envHook;
          };

          gpu = pkgs.mkShell {
            packages = corePackages ++ [ gpu.proof ];
            shellHook = baseHook + gpu.envHook + ''
              if [ "$RSM_GPU" = "1" ]; then
                echo "[gpu] driver found; torch will see the GPU. Verify: rsm-gpu-proof"
              else
                echo "[gpu] no NVIDIA driver on this machine -- torch will run on CPU."
              fi
            '';
          };

          spark-hadoop = pkgs.mkShell {
            packages = corePackages ++ [
              pkgs.procps
              sparkHadoop.java
              sparkHadoop.sparkHadoopEnv
              sparkHadoop.proof
              sparkHadoop.hdfsCtl
              sparkHadoop.kernelInstall
            ];
            shellHook = baseHook + ''
              # Prefer the uv base interpreter for PySpark if it is built.
              if [ -x "$RSM_UV_ENV/bin/python3" ]; then
                export PYSPARK_PYTHON="$RSM_UV_ENV/bin/python3"
                export PYSPARK_DRIVER_PYTHON="$RSM_UV_ENV/bin/python3"
              fi
              ${sparkHadoop.envHook}
              echo "[spark-hadoop] JAVA_HOME=$JAVA_HOME"
              echo "[spark-hadoop] SPARK_HOME=$SPARK_HOME"
              echo "[spark-hadoop] proof: run 'rsm-spark-hadoop-proof'"
            '';
          };
        });

      apps = forAllSystems (pkgs:
        let
          system = pkgs.stdenv.hostPlatform.system;
          rsmScripts = mkRsmScripts pkgs;
          sparkHadoop = import ./spark-hadoop {
            inherit pkgs;
            python = pkgs.python313;
          };
          gpu = import ./gpu {
            inherit pkgs;
            python = pkgs.python313;
          };
          checkApp = pkgs.writeShellApplication {
            name = "rsm-check";
            runtimeInputs = (builtins.attrValues rsmScripts) ++ (with pkgs; [
              python313
              uv
              (mkQuarto pkgs)
              postgresql_16
              pgweb
              git
              git-lfs
              gh
              nodejs_22
              coreutils
              gnugrep
            ]);
            excludeShellChecks = [ "SC1090" "SC1091" "SC2164" ];
            text = rsmEnvHeader + "\n" + nativeEnvHook pkgs + builtins.readFile ./tests/check-default.sh;
          };
        in
        {
          check = {
            type = "app";
            program = "${checkApp}/bin/rsm-check";
            meta.description = "Run the RSM-MSBA default-shell smoke checks";
          };
          check-spark-hadoop = {
            type = "app";
            program = "${sparkHadoop.proof}/bin/rsm-spark-hadoop-proof";
            meta.description = "Run the RSM-MSBA Spark/Hadoop PySpark proof";
          };
          check-gpu = {
            type = "app";
            program = "${gpu.proof}/bin/rsm-gpu-proof";
            meta.description = "Check NVIDIA driver + CUDA reachability (and torch, if installed)";
          };
          rsm-setup = {
            type = "app";
            program = "${rsmScripts.rsm-setup}/bin/rsm-setup";
            meta.description = "Bootstrap the RSM-MSBA workspace (uv env, kernel, folders)";
          };
        });

      nixosModules.rsm-server = import ./nixos/rsm-server.nix;

      formatter = forAllSystems (pkgs: pkgs.nixpkgs-fmt);
    };
}
