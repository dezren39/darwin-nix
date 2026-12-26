# SPDX-License-Identifier: MIT OR Apache-2.0
{ runCommand, fetchurl }:
let
  # Official Snowflake ONNX int8 export. Hashes checked against HF LFS metadata;
  # no model code executes, and builds never depend on a user's mutable cache.
  base = "https://huggingface.co/Snowflake/snowflake-arctic-embed-m-v2.0/resolve/95c2741480856aa9666782eb4afe11959938017f";
  files = {
    "config.json" = "sha256-Lgs4bnqCaQOwbDAfjU3eKsYnn3zNPqEfOREBmh7gvAU=";
    "tokenizer.json" = "sha256-8cxErX+q7sRyQYZINUc/1UA/LalGc/P3ZKd+vLCoA+w=";
    "tokenizer_config.json" = "sha256-bwBRRiCv8BuotykbI5TpjaylviZMt0OAUjLZridJSyo=";
    "onnx/model_int8.onnx" = "sha256-A9kjuxhQ69zLBo4vOr2KpD/oHFDQfQN+8QP+PQ+3jjs=";
  };
  assets = builtins.mapAttrs (
    file: hash:
    fetchurl {
      url = "${base}/${file}";
      inherit hash;
    }
  ) files;
in
runCommand "snowflake-arctic-embed-m-v2-snapshot" { } ''
  mkdir -p $out/onnx
  cp ${assets."config.json"} $out/config.json
  cp ${assets."tokenizer.json"} $out/tokenizer.json
  cp ${assets."tokenizer_config.json"} $out/tokenizer_config.json
  cp ${assets."onnx/model_int8.onnx"} $out/onnx/model_int8.onnx
''
