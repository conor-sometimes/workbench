# mkToolbox: a per-project, on-demand container toolbox. Nix builds a small OCI image (the durable,
# deduplicated artifact — it lives in the store, no container runs until a job does); `.run` spins a
# throwaway `podman run --rm` container with CPU/memory caps, the project bind-mounted at /work, runs
# one command, and tears the container down. Many toolboxes = many cheap images, zero idle containers.
#
# This is a different lifecycle from the always-on podman boxes (agent containment): those are
# long-lived and ssh-in; these exist only while a command runs. For a trusted project the container
# is for reproducibility + resource caps, not isolation.
#
#   tb = mkToolbox { name = "pktlib"; packages = p: [ p.uv p.python313 ]; };
#   nix run <repo>#pktlib -- just test                 # in the repo, on-demand container
#   nix run <repo>#pktlib -- --cpus 4 --memory 8g -- just soak 1
#
# Network: the container gets the host account's own egress, nothing more. On a contained host the
# account's proxy listens on the host's loopback (127.0.0.1:PORT), which a container's 127.0.0.1 is
# not; so the runner gives the container pasta networking with the host loopback mapped to
# 169.254.1.2 and points the proxy variables there. pasta's sockets belong to the account, so its
# wall and allow-list still apply. Never --network host: processes under a non-root container uid run
# as one of the account's subuids, which a uid-owner wall does not match. `--offline` = no network.
#
# Queue: `queue = "heavy"` (or `--queue NAME`) takes a per-account flock before the container starts,
# so two heavy jobs of any toolbox sharing that queue name run one after the other, not at once.
#
# Sharing: the image is streamed (streamLayeredImage), so the store holds only the packages, never a
# tarball copy of them; podman builds its layers at `podman load`. A toolbox on a container base
# (`base = "unity"`) is layered in tiers: the common userland, then each base's own packages, then
# its own, each tier laid out by the same rule from the same paths. So a base's layers are
# byte-identical in every image built on it, and podman stores them once: a second project on the
# same base costs only its own layers.
{ pkgs, resolveBase ? (_: _: throw "mkToolbox: no base registry") }:

let mk = spec@{
  name,
  packages ? (_: [ ]),          # project tools in the image (a function of nixpkgs)
  resources ? { },              # { cpus = 4; memory = "8g"; } defaults for the run
  env ? { },                    # extra container environment (NAME = "value")
  queue ? "",                   # default queue name ("" = none): one job per queue at a time
  tag ? null,                   # null = the image's own store hash (a rebuild never reuses a stale image)
  base ? null,                 # the base env this project sits under (bases/default.nix): workbench.projects.<base>.<project>
  baseArgs ? { },              # what this project needs of its base (e.g. { version = "..."; } for unity)
  devices ? null,              # host devices to pass in (e.g. [ "/dev/dri" ] for a GPU); null = the base's
  gpuDriver ? null,            # a Mesa driver tree linked at /run/opengl-driver; null = the base's
  loader ? false,              # link the glibc loader at /lib64/ld-linux-x86-64.so.2 (for foreign glibc-native binaries)
  gitRemote ? null,            # { repo; cache; }: the host's bare repo (mounted ro) and checkout cache (rw)
}:

let
  cpus = toString (resources.cpus or 4);
  memory = resources.memory or "8g";

  # The image: a minimal userland (bash/coreutils/git + TLS roots, /usr/bin/env, /bin/sh, a passwd
  # for tools that look the user up, a writable /tmp), the base's tools, the project's tools.
  userland = (with pkgs; [ bashInteractive coreutils gitMinimal cacert ])
    ++ (with pkgs.dockerTools; [ usrBinEnv binSh fakeNss ]);
  baseEnv = if base == null then null else resolveBase base baseArgs;
  # GPU passthrough (render nodes) and the Mesa tree nixpkgs' GL/EGL apps look for at /run/opengl-driver
  devs = if devices != null then devices else (if baseEnv != null then baseEnv.devices or [ ] else [ ]);
  driver = if gpuDriver != null then gpuDriver else (if baseEnv != null then baseEnv.gpuDriver or null else null);
  useLoader = loader || (baseEnv != null && baseEnv.loader or false);
  allEnv = (if baseEnv != null then baseEnv.env or { } else { }) // env;   # a project keeps its base's variables
  # tiers of contents, outermost first: [ userland  <each base's packages>  <ours> ]
  tiers = (if baseEnv != null && baseEnv ? tiers then baseEnv.tiers else [ userland ]) ++ [ (packages pkgs) ];
  # layers: split off each tier's closure in turn (what earlier tiers hold stays in theirs), then lay
  # out each by popularity within it alone, so a tier's layers never depend on what comes after it
  byPopularity = n: [ "pipe" [ [ "popularity_contest" ] [ "limit_layers" n ] ] ];
  pipeline = ts:
    if builtins.length ts == 1 then byPopularity 30
    else [ "pipe" [
      [ "subcomponent_out" (map toString (builtins.head ts)) ]
      [ "over" "main" (byPopularity 30) ]
      [ "over" "rest" (pipeline (builtins.tail ts)) ]
      [ "flatten" ]
    ] ];
  image = pkgs.dockerTools.streamLayeredImage {
    name = "toolbox-${name}";
    inherit tag;
    contents = pkgs.lib.unique (builtins.concatLists tiers);
    layeringPipeline = [ (pipeline tiers) ];
    extraCommands = "mkdir -p -m 1777 tmp"
      + pkgs.lib.optionalString (driver != null) "\nmkdir -p run && ln -s ${driver} run/opengl-driver"
      + pkgs.lib.optionalString useLoader "\nmkdir -p lib64 && ln -s ${pkgs.glibc}/lib/ld-linux-x86-64.so.2 lib64/ld-linux-x86-64.so.2";
    config.WorkingDir = "/work";
  };

  # the project's git remote on this host (workbench.projects.<base>.<project>.gitRemote): the bare
  # repo read-only and the checkout cache read-write, each at its host path, so a worktree made on
  # either side (its .git file holds an absolute path) resolves on the other
  gitMounts = pkgs.lib.optionalString (gitRemote != null) ''
    gitrepo=${pkgs.lib.escapeShellArg gitRemote.repo}; gitcache=${pkgs.lib.escapeShellArg gitRemote.cache}
    if [ -f "$gitrepo/HEAD" ]; then
      mkdir -p "$gitcache"
      extra+=(-v "$gitrepo:$gitrepo:ro" -v "$gitcache:$gitcache"
              -e "WORKBENCH_GIT_REPO=$gitrepo" -e "WORKBENCH_GIT_CACHE=$gitcache")
    fi
  '';

  # Extra `-e NAME=value` flags for podman, from `env`.
  envFlags = pkgs.lib.concatStringsSep " "
    (pkgs.lib.mapAttrsToList (k: v: "-e ${pkgs.lib.escapeShellArg "${k}=${v}"}") allEnv);

  run = pkgs.writeShellApplication {
    name = "toolbox-${name}";
    runtimeInputs = [ pkgs.podman pkgs.util-linux pkgs.coreutils pkgs.gnused pkgs.systemd ];   # systemd: journalctl (the run's peak)
    text = ''
      img="toolbox-${name}:${image.imageTag}"
      cpus="${cpus}"; memory="${memory}"; repo="$PWD"; queue="${queue}"; offline=0; cname=""
      extra=()
      # options before `--`: --cpus N | --memory M | --repo DIR | --queue NAME | --no-queue
      #                      | --offline | --env NAME=VALUE (repeatable) | --name CONTAINER
      #                      | --podman-arg ARG (repeatable; e.g. --cpu-shares=64 for a background job)
      while [ $# -gt 0 ] && [ "$1" != "--" ]; do
        case "$1" in
          --cpus)     cpus="$2";   shift 2 ;;
          --memory)   memory="$2"; shift 2 ;;
          --repo)     repo="$2";   shift 2 ;;
          --queue)    queue="$2";  shift 2 ;;
          --no-queue) queue="";    shift ;;
          --offline)  offline=1;   shift ;;
          --env)      extra+=(-e "$2"); shift 2 ;;
          --name)     cname="$2";  shift 2 ;;
          --podman-arg) extra+=("$2"); shift 2 ;;
          *) break ;;
        esac
      done
      [ "''${1:-}" = "--" ] && shift
      [ "''${1:-}" = "-c" ] && shift   # accept the decomp envs' `-- -c 'cmd'` form too, so both read alike
      [ $# -gt 0 ] || { echo "usage: toolbox-${name} [--cpus N --memory M --repo DIR --queue Q --offline --env K=V --name C --podman-arg A] -- [-c] <cmd...>" >&2; exit 2; }

      # load the nix-built image into podman once per build (its tag is the image's store hash, so a
      # rebuilt image is a new tag), then drop this toolbox's older tags (in-use ones stay)
      if ! podman image exists "$img"; then
        ${image} | podman load -q >/dev/null
        podman images --format '{{.Repository}}:{{.Tag}}' "localhost/toolbox-${name}" | grep -v ":${image.imageTag}$" \
          | xargs -r podman rmi >/dev/null 2>&1 || true
      fi

      # network: the account's proxy through pasta's host-loopback map (see the header), or none
      net=(--http-proxy=false)
      if [ "$offline" = 1 ]; then
        net+=(--network none)
      else
        p="''${https_proxy:-''${HTTPS_PROXY:-}}"
        case "$p" in
          *://127.0.0.1:*|*://localhost:*)
            port="''${p##*:}"; port="''${port%%/*}"; u="http://169.254.1.2:$port"
            net+=(--network "pasta:--map-host-loopback,169.254.1.2"
                  -e "http_proxy=$u" -e "https_proxy=$u" -e "HTTP_PROXY=$u" -e "HTTPS_PROXY=$u"
                  -e "no_proxy=localhost,127.0.0.1" -e "NO_PROXY=localhost,127.0.0.1") ;;
          "") ;;
          *) net+=(-e "http_proxy=$p" -e "https_proxy=$p" -e "HTTP_PROXY=$p" -e "HTTPS_PROXY=$p") ;;
        esac
      fi
      # every run is named (toolbox-<name>-<time>-<pid> unless --name), so its summary can be found after
      cname="''${cname:-toolbox-${name}-$(date +%s)-$$}"; net+=(--name "$cname")

      # a persistent per-toolbox cache (package downloads survive between runs); /work is the project, rw
      cache="''${XDG_CACHE_HOME:-$HOME/.cache}/toolbox-${name}"; mkdir -p "$cache" "$repo/out"

      # the queue: one job per queue name at a time, across toolboxes and checkouts
      if [ -n "$queue" ]; then
        qdir="''${XDG_STATE_HOME:-$HOME/.local/state}/toolbox-queue"; mkdir -p "$qdir"
        exec 9>"$qdir/$queue.lock"
        if ! flock -n 9; then
          echo "toolbox-${name}: queued behind another '$queue' job; waiting..." >&2
          flock 9
          echo "toolbox-${name}: starting" >&2
        fi
      fi

      # GPU: pass each listed device that exists on this host, keeping the account's groups (render/video)
      gpu=()
      devices=(${pkgs.lib.concatMapStringsSep " " pkgs.lib.escapeShellArg devs})
      for d in "''${devices[@]}"; do
        if [ -e "$d" ]; then gpu+=(--device "$d"); fi
      done
      if [ ''${#gpu[@]} -gt 0 ]; then gpu+=(--group-add keep-groups); fi

      ${gitMounts}
      # not exec: after the run, the container's peak memory and CPU time against its caps (from its
      # scope's summary line in the account's journal), so a job near its memory cap shows before it
      # is killed. Signals still reach the container: podman proxies them (--sig-proxy), and a stop
      # of the job's unit signals podman itself.
      t0=$(date +%s); rc=0
      # shellcheck disable=SC2086
      podman run --rm \
        --cpus="$cpus" --memory="$memory" \
        -v "$repo":/work -v "$cache":/cache -w /work \
        -e HOME=/tmp -e XDG_CACHE_HOME=/cache -e UV_CACHE_DIR=/cache/uv \
        -e SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt \
        "''${net[@]}" "''${gpu[@]}" ${envFlags} "''${extra[@]}" \
        "$img" bash -lc "$*" || rc=$?
      # podman's own journal events name the container's id (its --cidfile goes with --rm); its scope's
      # summary line has the peak. systemd logs that line only for a run that used a noticeable amount.
      line=""
      for _ in 1 2 3 4 5; do
        cid=$(journalctl --user --since "@$t0" -o cat --output-fields=PODMAN_ID \
                PODMAN_EVENT=died PODMAN_NAME="$cname" 2>/dev/null | tail -n 1 || true)
        if [ -n "$cid" ]; then
          line=$(journalctl --user --since "@$t0" -o cat -u "libpod-$cid.scope" -g 'Consumed' 2>/dev/null | tail -n 1 || true)
        fi
        [ -n "$line" ] && break
        sleep 1
      done
      if [ -n "$line" ]; then
        cpu=$(sed -nE 's/.*Consumed (.*) CPU time over (.*) wall clock time.*/\1 CPU over \2/p' <<<"$line")
        peak=$(sed -nE 's/.* ([0-9.]+[KMGT]?) memory peak.*/\1/p' <<<"$line")
        cap=$(numfmt --from=iec "$(tr '[:lower:]' '[:upper:]' <<<"''${memory%[bB]}")" 2>/dev/null || true)
        pb=$(numfmt --from=iec "$peak" 2>/dev/null || true)
        pct=""
        if [[ "$cap" =~ ^[0-9]+$ && "$pb" =~ ^[0-9]+$ && "$cap" -gt 0 ]]; then pct=$(( pb * 100 / cap )); fi
        echo "toolbox-${name}: peak memory ''${peak:-?} of the $memory cap''${pct:+ ($pct%)}, ''${cpu:-CPU time unknown} (--cpus $cpus)" >&2
        if [ -n "$pct" ] && [ "$pct" -ge 85 ]; then
          if [ "$rc" = 137 ]; then
            echo "toolbox-${name}: exit 137 with the peak at the cap: the container was most likely killed for memory (raise --memory, or trim the job)" >&2
          else
            echo "toolbox-${name}: WARNING: the peak is $pct% of the memory cap; the next bigger run may be killed (raise --memory, or trim the job)" >&2
          fi
        fi
      fi
      exit "$rc"
    '';
  };
in
# the common project shape (same as a decomp env from mkDecompEnv): a runnable `run`, an optional
# interactive `shell`, an optional `image`, and the `runtime` tag. The flake treats every project
# alike by this shape — a decomp env and a container toolbox are just two runtimes.
{
  inherit name image run resources base baseArgs tiers;
  env = allEnv; loader = useLoader;
  devices = devs; gpuDriver = driver; inherit gitRemote;
  runtime = "container";
  shell = null;   # `nix develop` into a container isn't offered; use the FHS envs for that
  # host options the NixOS module adds under workbench.projects.<name>: the default caps, so a host
  # can size a toolbox to its box. `override` rebuilds only the runner; the image is unchanged.
  options = l: {
    cpus = l.mkOption {
      type = l.types.str; default = cpus;
      description = "Default CPU cap (podman --cpus) of this toolbox's runs; --cpus overrides it per run.";
    };
    memory = l.mkOption {
      type = l.types.str; default = memory;
      description = "Default memory cap (podman --memory) of this toolbox's runs; --memory overrides it per run.";
    };
  };
  # s: { cpus?; memory?; gitRemote?; } (gitRemote: from the module's gitRemote option, see module.nix)
  override = s: mk (spec // { resources = resources // removeAttrs s [ "gitRemote" ]; }
    // pkgs.lib.optionalAttrs (s ? gitRemote) { inherit (s) gitRemote; });
};
in
mk
