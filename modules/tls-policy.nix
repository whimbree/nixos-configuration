# TLS for every nginx that terminates it (gateway, wheatley, atlas).
# TLS 1.3 only, with 256-bit ciphers. Key exchange: any ML-KEM hybrid (an
# attacker must break both halves, so the curve alone decides nothing), then
# P-384 as the one classical fallback; no 256-bit curve on its own. Recent
# subexponential ECDLP results leave the larger curve the most margin.
# Certificates: ECDSA P-384, the strongest Let's Encrypt issues.
{ config, lib, ... }:
lib.mkIf config.services.nginx.enable {
  security.acme.defaults.keyType = "ec384";

  services.nginx = {
    sslProtocols = "TLSv1.3";
    sslCiphers = null; # TLS 1.2 and older only; TLS 1.3's are set below
    # Its group list includes P-256; ours replaces it.
    recommendedTlsSettings = lib.mkForce false;
    commonHttpConfig = ''
      ssl_ecdh_curve SecP384r1MLKEM1024:X25519MLKEM768:SecP256r1MLKEM768:secp384r1;
      ssl_conf_command Ciphersuites TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256;
      ssl_session_cache shared:SSL:10m;
      ssl_session_timeout 1d;
    '';
  };
}
