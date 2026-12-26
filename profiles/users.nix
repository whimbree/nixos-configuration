{ config, ... }: {
  # Declarative users only — passwd changes won't survive a rebuild.
  users.mutableUsers = false;

  # Password hashes come from each host's sops file (secrets/<host>.yaml),
  # decrypted before users are created.
  sops.secrets."bree-password-hash".neededForUsers = true;
  sops.secrets."root-password-hash".neededForUsers = true;

  users.users.bree = {
    isNormalUser = true;
    home = "/home/bree";
    hashedPasswordFile = config.sops.secrets."bree-password-hash".path;
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINfnYIsi2Obl8sSRYvyoUHPRanfUqwMhtp9c79tQofkZ whimbree@pm.me"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKAaFo+SMgaPgO9iwYrJQaZ44r+/70GucA7lb253SS/Y bree@pixel"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIH+baB6WxRgTBFQLoNNcw706A5Egd3gS5hCWl0nMDE+q bree@megakill"
    ];
  };

  # Kept (not locked): systemd's emergency shell asks for it.
  users.users.root.hashedPasswordFile = config.sops.secrets."root-password-hash".path;
}
