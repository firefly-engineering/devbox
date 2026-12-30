# Guest-side idle tracker, configured by modules/idle.nix.
{
  lib,
  writeShellApplication,
  coreutils,
  procps,

  # Names whose running processes count as activity.
  processes,
  # One-minute load average above which the guest is active; null ignores load.
  loadThreshold,
  # Group ids nix builders run under, as inclusive { first, last } ranges.
  buildGids,
  # Under /run: the tracker's own directory, and the one users put a hold in.
  stateDir,
  holdDir,
}:
let
  # The kernel keeps 15 bytes of a process name.
  comm = lib.substring 0 15;
  # nixpkgs wrappers exec `.NAME-wrapped`, with a `_` more per extra wrapping.
  processTests = lib.concatMap (name: [
    "$1 == ${lib.escapeShellArg (comm name)}"
    "$1 == ${lib.escapeShellArg (comm ".${name}-wrapped")}*"
  ]) processes;

  # In hundredths: bash has no fractions, and /proc/loadavg prints two decimals.
  loadLimit = builtins.floor (loadThreshold * 100 + 0.5);
in
writeShellApplication {
  name = "devbox-idle";
  runtimeInputs = [
    coreutils
    procps
  ];
  text = ''
    usage() {
      cat <<'USAGE'
    Usage: devbox-idle [hold|release]

      (no argument)  print the seconds since the guest was last active
      hold           keep the guest active until released (or rebooted)
      release        drop the hold
    USAGE
    }

    state=/run/${stateDir}/state
    hold=/run/${holdDir}/hold
    rtc=/sys/class/rtc/rtc0/since_epoch

    # Seconds between samples, and how far a clock may stray between two of
    # them before it means the guest was suspended.
    interval=30
    slack=5

    # All times below are seconds of uptime, which no clock correction moves.
    # wall_offset and rtc_offset say how far ahead of it the other clocks run.
    read_clocks() {
      local uptime
      read -r uptime _ </proc/uptime
      now="''${uptime%.*}"
      wall_offset=$(( $(date +%s) - now ))
      rtc_offset=$wall_offset
      if [[ -e $rtc ]]; then
        rtc_offset=$(( $(<"$rtc") - now ))
      fi
    }

    # A tty's atime is its last input: output only moves the mtime. A tty
    # nobody has typed on since it was opened is left out.
    read_ttys() {
      local tty atime ctime
      ttys=""
      while read -r tty atime ctime; do
        if (( atime > ctime )); then
          ttys+="$tty $atime"$'\n'
        fi
      done < <(
        shopt -s nullglob
        # A pty may vanish between the glob and the stat.
        stat -c '%n %X %Z' /dev/pts/[0-9]* /dev/tty[0-9]* \
          /dev/ttyS* /dev/ttyAMA* /dev/hvc* 2>/dev/null || true
      )
    }

    typed_since() {
      local before="$1" line
      while read -r line; do
        if [[ -n $line && $'\n'"$before" != *$'\n'"$line"$'\n'* ]]; then
          return 0
        fi
      done <<<"$ttys"
      return 1
    }

    loaded() {
      ${
        if loadThreshold == null then
          "return 1"
        else
          ''
            local load
            read -r load _ </proc/loadavg
            (( 10#''${load/./} > ${toString loadLimit} ))
          ''
      }
    }

    # Whether a process of this name counts as activity.
    listed() {
      ${if processes == [ ] then "return 1" else "[[ ${lib.concatStringsSep " || " processTests} ]]"}
    }

    # Whether a nix builder or a listed process exists.
    working() {
      local procs pid stat gid name args
      # Without a process list the answer is unknown, not idle.
      procs=$(ps -e -o pid=,stat=,egid=,comm=) || exit 1
      while read -r pid stat gid name; do
        if [[ $stat == Z* ]]; then continue; fi
        ${lib.concatMapStrings (range: ''
          if (( gid >= ${toString range.first} && gid <= ${toString range.last} )); then return 0; fi
        '') buildGids}
        if listed "$name"; then return 0; fi
        # The process that hands a build to a remote machine and waits for it.
        if [[ $name == nix ]]; then
          args=$(tr '\0' ' ' 2>/dev/null <"/proc/$pid/cmdline") || true
          if [[ " $args " == *" __build-remote "* ]]; then return 0; fi
        fi
      done <<<"$procs"
      return 1
    }

    write_state() {
      printf '%s\n' "$now $last_active $wall_offset $rtc_offset" "$ttys" >"$state.new"
      mv "$state.new" "$state"
    }

    read_state() {
      [[ -e $state ]] || return 1
      {
        read -r sampled last_active last_wall_offset last_rtc_offset
        last_ttys=""
        local line
        while read -r line; do last_ttys+="$line"$'\n'; done
      } <"$state"
    }

    # A suspended guest may see its own clocks stop, or see them jump. The
    # hardware clock is the hypervisor's and always moves on.
    resumed() {
      (( now - sampled > interval + slack
        || wall_offset - last_wall_offset > slack
        || rtc_offset - last_rtc_offset > slack ))
    }

    # Brings last_active up to date with what is going on now.
    sample() {
      read_ttys
      if resumed || [[ -e $hold ]] || typed_since "$last_ttys" \
        || loaded || working; then
        last_active=$now
      fi
    }

    # The service: samples for ever.
    cmd_track() {
      read_clocks
      read_ttys
      last_active=$now
      while true; do
        write_state
        sleep "$interval"
        read_state
        read_clocks
        sample
      done
    }

    # Looks for itself too, so activity since the last sample counts.
    cmd_report() {
      # Just after a resume or at boot the sample may be missing or old; the
      # service is about to write one.
      for (( tries = 0; tries <= interval + slack; tries++ )); do
        if read_state; then
          read_clocks
          if (( now - sampled <= interval + slack )); then
            sample
            echo $(( now - last_active ))
            return 0
          fi
        fi
        sleep 1
      done
      echo "error: no recent sample; is devbox-idle.service running?" >&2
      return 1
    }

    if [[ $# -gt 1 ]]; then
      usage >&2
      exit 2
    fi
    case "''${1:-}" in
      "")      cmd_report ;;
      hold)    [[ -e $hold ]] || touch "$hold" ;;
      release) rm -f "$hold" ;;
      # Run by devbox-idle.service.
      track)   cmd_track ;;
      -h|--help|help) usage ;;
      *)
        echo "unknown subcommand: $1" >&2
        usage >&2
        exit 2 ;;
    esac
  '';
}
