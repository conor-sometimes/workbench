# Thimble (private Unity 6 game, github conor-sometimes/thimble): all game rules are pure C# built and
# tested outside Unity by its dotnet/ solution. This toolbox runs the heavy, Unity-free half of its
# gates on a box with cores to spare, so the lanes' Macs stay responsive: `just test`, the scenario
# suites (`scenarios`, `scenarios-full`), the coverage ratchet, mutation testing (Stryker, `witch
# mutate`), the stress harness and soaks.
#
# How Thimble gets here: `THIMBLE_REMOTE=hokkaido-claude just remote <recipe>` (tools/remote_run.py; remote runs are
# opt-in per run) pushes the lane's commit to the host's bare repo (`git push <box>:repos/thimble.git
# +<sha>:refs/lanes/<lane>`, the gitRemote option below), fetches it into a mirror and checks it out in one worktree
# per lane, ~/.cache/workbench-git/thimble/lanes/<lane>, then runs `toolbox-thimble -- just <recipe>` there through
# agent-job. Recipes that need real LFS files, and THIMBLE_REMOTE_SYNC=rsync, still rsync the checkout to
# ~/thimble-ci/<lane> instead. By hand, on the host:
#
#   cd ~/.cache/workbench-git/thimble/lanes/<lane> && toolbox-thimble -- just test
#   toolbox-thimble --cpus 4 -- just scenarios-full --timings
#   nix run github:conor-sometimes/workbench#thimble -- -c 'just test'    # a workbench commit not on the host
#
# Caches: NuGet packages, the NuGet HTTP cache and dotnet's CLI home live in the toolbox cache
# (~/.cache/toolbox-thimble, mounted at /cache), and each worktree keeps its own obj/ and bin/ (a lane's
# worktree is reset in place, and rsync excludes them), so a repeat run restores and builds incrementally.
# Restore needs nuget.org in the account's egress allow-list; without it, a cache pre-filled from a
# machine that has restored (rsync ~/.nuget/packages/ to ~/.cache/toolbox-thimble/nuget/) is enough.
#
# After each run the runner prints the container's peak memory and CPU time against its caps (and a
# warning at 85% of the memory cap), so a run creeping up on the cap shows before it is killed.
#
# Unity itself (unity-check, unity-test, scenarios-mono: they need the Editor's compiler and its Mono)
# comes from the `unity` base this project sits under (bases/default.nix), at Thimble's pinned editor
# version (Unity, unity-fhs and THIMBLE_UNITY come from it). Host option:
# workbench.projects.unity.thimble.enable.
{ pkgs, lib, tools }:

let
  # Thimble's justfile needs just >= 1.5x (`[windows] set shell`, `[script]`); nixos-26.05 has 1.51, which
  # rejects it ("extraneous attribute"). Upstream's static musl release, pinned (the Macs run 1.59).
  just = pkgs.stdenvNoCC.mkDerivation rec {
    pname = "just"; version = "1.59.0";
    src = pkgs.fetchurl {
      url = "https://github.com/casey/just/releases/download/${version}/just-${version}-x86_64-unknown-linux-musl.tar.gz";
      sha256 = "0gm20dcjvy0ymb11pr2hnvw6z1ccijimrr9m21y521kggdhl9420";
    };
    sourceRoot = ".";
    installPhase = "install -Dm755 just $out/bin/just";
  };
in
lib.mkToolbox {
  name = "thimble";
  base = "unity";  # workbench.projects.unity.thimble
  baseArgs.version = "6000.6.9f1"; # the Editor Thimble is pinned to
  packages = p: [ just ] ++ (with p; [   # just: the recipes (pinned above); the .NET SDK comes from the unity base (lib/toolsets.nix dotnet)
    python3                        # tools/*.py
    gnugrep gnused gawk findutils diffutils gnutar gzip procps which rsync   # what recipes shell out to
  ]);
  # Sized to the claude account on hokkaido, not to the box. The box: Ryzen 5 3400G, 4 cores / 8
  # threads, 29 GB. The account's slice (nixos-config hosts/hokkaido/claude-containment.nix) gets 6 of
  # the 8 threads (CPUQuota 600%, so `nproc` in it says 6) and MemoryHigh 18G / MemoryMax 20G, leaving
  # 2 threads and ~9 GB to the host, its services and Conor. Inside that: 5.5 CPUs leaves the account's
  # ssh and agent-job bookkeeping a half, and a background farm step (--cpu-shares=64, its own --cpus)
  # only takes what this leaves idle. 12g + the farm's 5g stays under the 18G throttle point; two
  # 12g jobs at once (a land beside a heavy job) do not: pass --memory to the second.
  # Measured peaks (journal, 2026-12): scenarios-full 4.8G, a Stryker mutation run 7.1G.
  resources = { cpus = "5.5"; memory = "12g"; };
  queue = "heavy";                 # one heavy job at a time on the box, whichever checkout asks
  env = {
    DOTNET_CLI_TELEMETRY_OPTOUT = "1";
    DOTNET_NOLOGO = "1";
    DOTNET_SKIP_FIRST_TIME_EXPERIENCE = "1";
    DOTNET_CLI_WORKLOAD_UPDATE_NOTIFY_DISABLE = "1";
    DOTNET_CLI_HOME = "/cache/dotnet-home";        # first-run sentinel, tool shims: kept between runs
    NUGET_PACKAGES = "/cache/nuget";               # the global packages folder: kept between runs
    NUGET_HTTP_CACHE_PATH = "/cache/nuget-http";
    NUGET_CERT_REVOCATION_MODE = "offline";        # CRL/OCSP hosts are plain http and not on the wall
    MSBUILDDISABLENODEREUSE = "1";                 # no build servers left behind in a throwaway container
    DOTNET_CLI_USE_MSBUILD_SERVER = "0";
    THIMBLE_HOST = "workbench";                    # lets Thimble's tools say where they ran
  };
}
