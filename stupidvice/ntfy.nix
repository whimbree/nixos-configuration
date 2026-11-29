# A second ntfy server, so alerts about wheatley (which runs the first one)
# still reach the phone. Subscribe to the "monitoring" topic on both servers.
#
# Users and tokens are declared (from sops), not created by hand:
#   bree       reads "monitoring" (the phone app); password in
#              ntfy-bree-password, readable with
#              sops -d --extract '["ntfy-bree-password"]' secrets/stupidvice.yaml
#   publisher  writes "monitoring", with two tokens: gatus's and this host's
#              failure notices (modules/failure-notify.nix)
{ config, lib, pkgs, ... }:
let
  meta = import ./meta.nix;
  s = config.sops.placeholder;
in {
  sops.secrets = {
    "ntfy-bree-hash" = { };
    "ntfy-publisher-hash" = { };
    "ntfy-gatus-token" = { };
    # failure-notify's token (it declares the secret itself).
  };
  sops.templates."ntfy-auth".restartUnits = [ "ntfy-sh.service" ];
  sops.templates."ntfy-auth".content = ''
    NTFY_AUTH_USERS=bree:${s."ntfy-bree-hash"}:user,publisher:${s."ntfy-publisher-hash"}:user
    NTFY_AUTH_ACCESS=bree:monitoring:ro,publisher:monitoring:wo
    NTFY_AUTH_TOKENS=publisher:${s."ntfy-gatus-token"}:gatus,publisher:${s.ntfy_token}:failure-notify
  '';

  services.ntfy-sh = {
    enable = true;
    settings = {
      base-url = "https://${meta.publicName}";
      listen-http = "127.0.0.1:2586";
      behind-proxy = true;
      auth-default-access = "deny-all";
      auth-file = "/var/lib/ntfy-sh/user.db";
      cache-file = "/var/lib/ntfy-sh/cache.db";
      cache-duration = "72h";
    };
  };

  systemd.services.ntfy-sh = {
    serviceConfig = {
      EnvironmentFile = config.sops.templates."ntfy-auth".path;
      # A plain state directory, bind-mounted from /services (persist.nix);
      # see wheatley/services/ntfy.nix for why not DynamicUser.
      DynamicUser = lib.mkForce false;
    };
  };
}
