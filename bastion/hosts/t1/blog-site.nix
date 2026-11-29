# The blog (github:whimbree/blog, a flake input with its theme submodule),
# built with Zola into static files that nginx serves (blog.nix).
#
# Zola 0.19.2, as the blog's own Dockerfile uses: zola 0.22+ (nixpkgs) dropped
# `highlight_theme`'s themes and its template engine rejects the terminimal
# theme. Moving to the current Zola means updating the theme in the blog repo.
{ stdenvNoCC, fetchurl, autoPatchelfHook, stdenv, src }:
let
  zola = stdenvNoCC.mkDerivation rec {
    pname = "zola";
    version = "0.19.2";
    src = fetchurl {
      url = "https://github.com/getzola/zola/releases/download/v${version}/zola-v${version}-x86_64-unknown-linux-gnu.tar.gz";
      hash = "sha256-B5jmm4bGKN3LJk69hsjMjc52cLkEkGC/lPqnP2hXzZw=";
    };
    sourceRoot = ".";
    nativeBuildInputs = [ autoPatchelfHook ];
    buildInputs = [ stdenv.cc.cc.lib ];
    installPhase = "install -Dm755 zola $out/bin/zola";
  };
in
stdenvNoCC.mkDerivation {
  pname = "blog-site";
  version = src.shortRev or "dirty";
  inherit src;
  nativeBuildInputs = [ zola ];
  buildPhase = ''
    runHook preBuild
    zola build --base-url https://blog.bspwr.com --output-dir $out
    runHook postBuild
  '';
  dontInstall = true;
}
