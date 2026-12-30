# VM tests of `devbox.idle`, through the guest's `devbox-idle` command: the
# interface the parent host uses. Separate tests, so that they run in parallel.
{
  lib,
  path,
  pkgs,
  runCommand,
  makeWrapper,
  bash,
  coreutils,
  testers,
}:
let
  sshKeys = import "${path}/nixos/tests/ssh-keys.nix" pkgs;

  # A long-lived program per name; `claude` behind a nixpkgs wrapper.
  agents = runCommand "agents" { nativeBuildInputs = [ makeWrapper ]; } ''
    mkdir -p $out/bin
    cp ${bash}/bin/bash $out/bin/agent
    cp ${bash}/bin/bash $out/bin/claude
    cp ${bash}/bin/bash $out/bin/unlisted
    wrapProgram $out/bin/claude
  '';

  mkTest =
    {
      name,
      nodes,
      testScript,
    }:
    testers.runNixOSTest {
      name = "devbox-${name}";
      defaults = {
        imports = [
          ../modules/options.nix
          ../modules/idle.nix
        ];
        devbox.idle.enable = true;
        devbox.idle.loadThreshold = lib.mkDefault null;
      };
      inherit nodes;
      testScript = ''
        def start_tracking(machine):
            machine.wait_for_unit("devbox-idle.service")
            # The test driver types its commands on this terminal.
            machine.succeed("rm /dev/hvc0")

        def idle(machine):
            return int(machine.succeed("devbox-idle"))

        def wait_idle(machine, seconds):
            machine.wait_until_succeeds(f"test $(devbox-idle) -ge {seconds}", timeout=120)

        start_all()
        ${testScript}
      '';
    };
in
{
  idle-activity = mkTest {
    name = "idle-activity";
    nodes.machine = {
      devbox.idle.processes = [
        "agent"
        "claude"
        # As when two modules list it.
        "claude"
      ];
      environment.systemPackages = [ agents ];
      services.openssh.enable = true;
      users.users.root.openssh.authorizedKeys.keys = [ sshKeys.snakeOilPublicKey ];
      users.users.alice.isNormalUser = true;
    };
    testScript = ''
      ssh = "ssh -i /root/key -o StrictHostKeyChecking=no"
      start_tracking(machine)
      machine.wait_for_unit("sshd.service")
      machine.succeed("install -m 600 ${sshKeys.snakeOilPrivateKey} /root/key")

      with subtest("an open connection with no input is not activity"):
          machine.succeed("mkfifo /root/keyboard")
          machine.succeed(
              f"(exec 3<>/root/keyboard; exec {ssh} -tt localhost cat <&3) >/root/screen 2>&1 &"
          )
          machine.wait_until_succeeds("pgrep -x cat", timeout=120)
          # Past a sample taken with the connection open.
          wait_idle(machine, 40)

      with subtest("asking over a terminal is not activity"):
          answer = machine.succeed(f"{ssh} -tt localhost devbox-idle </dev/null 2>/dev/null")
          assert int(answer) >= 40, answer

      with subtest("terminal input is activity"):
          machine.succeed("echo hello >/root/keyboard")
          machine.wait_until_succeeds("grep hello /root/screen", timeout=120)
          assert idle(machine) < 10

      with subtest("only a listed process is activity"):
          machine.succeed("unlisted -c 'sleep 1000; :' >/dev/null 2>&1 &")
          wait_idle(machine, 10)
          for name in ["agent", "claude"]:
              machine.succeed(f"{name} -c 'sleep 1000; :' >/dev/null 2>&1 & echo $! >/root/pid")
              machine.wait_until_succeeds("test $(devbox-idle) -eq 0", timeout=120)
              machine.sleep(3)
              assert idle(machine) == 0
              machine.succeed("kill $(cat /root/pid)")
              wait_idle(machine, 3)

      with subtest("a user can hold the guest awake and release it"):
          machine.succeed("devbox-idle hold")
          machine.succeed("su - alice -c 'devbox-idle hold'")
          machine.succeed("systemctl restart devbox-idle.service")
          machine.sleep(5)
          assert idle(machine) == 0
          machine.succeed("su - alice -c 'devbox-idle release'")
          wait_idle(machine, 3)

      with subtest("without the tracker the command fails"):
          machine.succeed("systemctl stop devbox-idle.service")
          machine.fail("devbox-idle")
    '';
  };

  idle-resume = mkTest {
    name = "idle-resume";
    nodes.machine.devbox.idle.loadThreshold = 4;
    testScript = ''
      import time

      start_tracking(machine)

      with subtest("the count restarts when the guest's clocks stood still"):
          wait_idle(machine, 15)
          machine.send_monitor_command("stop")
          time.sleep(15)
          machine.send_monitor_command("cont")
          assert idle(machine) < 10

      with subtest("the count restarts when the wall clock jumps ahead"):
          wait_idle(machine, 15)
          machine.succeed("date -s '+2 hours'")
          assert idle(machine) < 10

      with subtest("load is activity"):
          wait_idle(machine, 10)
          machine.succeed("for _ in $(seq 12); do (while :; do :; done) >/dev/null 2>&1 & done")
          machine.wait_until_succeeds("test $(devbox-idle) -eq 0", timeout=120)
    '';
  };

  idle-build = mkTest {
    name = "idle-build";
    nodes = {
      users = {
        programs.ssh.extraConfig = "StrictHostKeyChecking no";
      };
      ranges = {
        nix.settings = {
          auto-allocate-uids = true;
          experimental-features = [ "auto-allocate-uids" ];
        };
        services.openssh.enable = true;
        users.users.root.openssh.authorizedKeys.keys = [ sshKeys.snakeOilPublicKey ];
      };
    };
    testScript = ''
      import shlex

      # Asleep, so that nothing but its existence gives the build away.
      def start_build(machine, options=""):
          build = f"""
            nix-build --option substitute false {options} -E 'derivation {{
              name = "quiet";
              system = builtins.currentSystem;
              builder = builtins.storePath "${bash}/bin/bash";
              args = [ "-c" "''${{builtins.storePath "${coreutils}"}}/bin/sleep 1000" ];
            }}'
          """
          machine.succeed(
              "systemd-run -u build --expand-environment=no --setenv=HOME=/root"
              f" --setenv=PATH=$PATH --setenv=NIX_REMOTE=daemon sh -c {shlex.quote(build)}"
          )

      def check_build(machine, builder):
          builder.wait_until_succeeds("pgrep -f '^[^ ]*/bin/sleep 1000'", timeout=120)
          machine.sleep(3)
          assert idle(machine) == 0
          machine.succeed("systemctl stop build.service")
          wait_idle(machine, 3)

      for machine in [users, ranges]:
          start_tracking(machine)
          wait_idle(machine, 10)
          start_build(machine)
      for machine in [users, ranges]:
          check_build(machine, machine)

      with subtest("a build on a remote machine is activity"):
          ranges.wait_for_unit("sshd.service")
          users.succeed("install -m 600 ${sshKeys.snakeOilPrivateKey} /root/key")
          builders = "ssh-ng://root@ranges - /root/key"
          start_build(users, f"--max-jobs 0 --option builders {shlex.quote(builders)}")
          check_build(users, ranges)
    '';
  };
}
