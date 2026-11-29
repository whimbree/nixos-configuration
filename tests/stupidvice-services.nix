# VM test of stupidvice's alerting (stupidvice/ntfy.nix, gatus.nix and
# modules/failure-notify.nix), with real sops-nix and throwaway secrets: the
# declared ntfy users and tokens work, gatus raises an alert through the local
# ntfy, and a failed unit's notice arrives there too. Not covered: nginx and
# the certificate, and the DNS record (they need Porkbun). Run with
#   nix build -L --impure --expr 'let f = builtins.getFlake "git+file:///etc/nixos"; in import /etc/nixos/tests/stupidvice-services.nix { inherit (f.inputs) nixpkgs sops-nix; }'
{ nixpkgs, sops-nix }:
let
  pkgs = nixpkgs.legacyPackages.x86_64-linux;
  lib = pkgs.lib;
  password = "phone-password";

  secrets = pkgs.runCommand "stupidvice-test-secrets" {
    nativeBuildInputs = [ pkgs.age pkgs.sops pkgs.ntfy-sh ];
  } ''
    mkdir $out
    age-keygen -o $out/key.txt 2>/dev/null
    recipient=$(age-keygen -y $out/key.txt)
    hash() { printf '%s\n%s\n' "$1" "$1" | ntfy user hash 2>/dev/null | tail -1 | sed 's/.*\r//'; }
    cat > plain.yaml <<EOF
    porkbun-api-key: unused
    porkbun-secret-api-key: unused
    ntfy-bree-password: ${password}
    ntfy-bree-hash: '$(hash ${password})'
    ntfy-publisher-hash: '$(hash publisher-password)'
    ntfy-gatus-token: tk_gatusgatusgatusgatusgatus0000
    ntfy_token: tk_hosthosthosthosthosthost00000
    EOF
    sops encrypt --age "$recipient" --input-type yaml --output-type yaml plain.yaml > $out/secrets.yaml
  '';
in
pkgs.testers.runNixOSTest {
  name = "stupidvice-services";

  nodes.machine = { config, ... }: {
    imports = [
      sops-nix.nixosModules.sops
      ../stupidvice/ntfy.nix
      ../stupidvice/gatus.nix
      ../modules/failure-notify.nix
    ];
    _module.args.self = { };
    sops.defaultSopsFile = "${secrets}/secrets.yaml";
    # The key must not be a store path; sops runs after /etc is set up.
    environment.etc."sops-test-key.txt".source = "${secrets}/key.txt";
    sops.age.keyFile = "/etc/sops-test-key.txt";
    system.activationScripts.setupSecrets.deps = [ "etc" ];
    sops.age.sshKeyPaths = [ ];
    sops.validateSopsFiles = false;

    homelab.failureNotify.url = "http://127.0.0.1:2586/monitoring";
    networking.hostName = "stupidvice";

    # One endpoint that is down, checked quickly, alerting after one failure.
    services.gatus.settings.endpoints = lib.mkForce [{
      name = "nothing-listens";
      group = "test";
      url = "tcp://127.0.0.1:9";
      interval = "2s";
      conditions = [ "[CONNECTED] == true" ];
      alerts = [{ type = "ntfy"; failure-threshold = 1; }];
    }];

    systemd.services.always-fails = {
      unitConfig.OnFailure = [ "ntfy-unit-result@%n.service" ];
      serviceConfig.Type = "oneshot";
      script = "echo 'error: this is the failure'; exit 3";
    };

    environment.systemPackages = [ pkgs.curl pkgs.jq ];
  };

  testScript = ''
    machine.wait_for_unit("ntfy-sh.service")
    machine.wait_for_open_port(2586)
    url = "http://127.0.0.1:2586/monitoring"
    poll = f"curl -sf -u bree:${password} '{url}/json?poll=1&since=all'"

    with subtest("declared users and tokens"):
        machine.succeed(f"curl -sf -u bree:${password} -o /dev/null '{url}/json?poll=1'")
        machine.fail(f"curl -sf -d x -u bree:${password} {url}")  # read-only
        machine.fail(f"curl -sf -d x {url}")  # anonymous
        machine.fail(f"curl -sf -o /dev/null '{url}/json?poll=1'")
        machine.succeed(f"curl -sf -o /dev/null -H 'Authorization: Bearer tk_gatusgatusgatusgatusgatus0000' -d token-works {url}")
        machine.succeed(f"curl -sf -o /dev/null -H 'Authorization: Bearer tk_hosthosthosthosthosthost00000' -d host-token-works {url}")
        machine.fail(f"curl -sf -o /dev/null -H 'Authorization: Bearer tk_wrongwrongwrongwrongwrong0000' -d x {url}")

    with subtest("gatus alerts through the local ntfy"):
        machine.wait_for_unit("gatus.service")
        machine.wait_until_succeeds(f"{poll} | grep -q nothing-listens", timeout=90)

    with subtest("a failed unit's notice arrives"):
        machine.fail("systemctl start always-fails.service")
        machine.wait_until_succeeds(f"{poll} | jq -r .title | grep -q 'stupidvice: always-fails.service failed'", timeout=60)
        machine.succeed(f"{poll} | jq -r .message | grep -q 'this is the failure'")
  '';
}
