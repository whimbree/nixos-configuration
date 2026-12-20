# TLS for every nginx that terminates it (gateway, wheatley, atlas), and
# the certificates of every host that has any (those plus webrtc).
# TLS 1.3 only, with 256-bit ciphers. Key exchange: any ML-KEM hybrid (an
# attacker must break both halves, so the curve alone decides nothing), then
# P-384 as the one classical fallback; no 256-bit curve on its own. Recent
# subexponential ECDLP results leave the larger curve the most margin.
# Certificates: ECDSA P-384 from ZeroSSL, wildcards included. Its account
# binding (EAB) is in each host's sops file as zerossl-eab-kid/-hmac.
{ config, lib, ... }:
let
  certs = config.security.acme.certs;
in
lib.mkMerge [
  (lib.mkIf (certs != { }) {
    security.acme.defaults = {
      keyType = "ec384";
      server = "https://acme.zerossl.com/v2/DV90";
    };

    sops.secrets."zerossl-eab-kid" = { };
    sops.secrets."zerossl-eab-hmac" = { };
    sops.templates."zerossl-eab".content = ''
      LEGO_EAB=true
      LEGO_EAB_KID=${config.sops.placeholder."zerossl-eab-kid"}
      LEGO_EAB_HMAC=${config.sops.placeholder."zerossl-eab-hmac"}
    '';
    # Next to each certificate's own environment file (the DNS credentials).
    systemd.services = lib.mapAttrs' (name: _:
      lib.nameValuePair "acme-order-renew-${name}" {
        serviceConfig.EnvironmentFile = [ config.sops.templates."zerossl-eab".path ];
      }) certs;
  })

  (lib.mkIf config.services.nginx.enable {
    services.nginx = {
      sslProtocols = "TLSv1.3";
      # No TLS 1.2 cipher list: TLS 1.2 is off. TLS 1.3's ciphers: Ciphersuites below.
      sslCiphers = null;
      # Its group list includes P-256; ours replaces it.
      recommendedTlsSettings = lib.mkForce false;
      commonHttpConfig = ''
        ssl_ecdh_curve SecP384r1MLKEM1024:X25519MLKEM768:SecP256r1MLKEM768:secp384r1;
        ssl_conf_command Ciphersuites TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256;
        ssl_session_cache shared:SSL:10m;
        ssl_session_timeout 1d;
      '';
    };
  })
]
