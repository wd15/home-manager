# secrets/secrets.nix
let
  pippiKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINOQOCuWhMbi+7B5G6EQanpzLBxIp+61u+p/2eV7BBbS wd15@pippi";
  lilyKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIJK9Wl4DaAdXggpcc9fWWpqkJdiWZNcyIhqncT/9Edx wd15@lily-agenix";
  keys = [ pippiKey lilyKey ];
in
{
  "opencommit-api-key.age".publicKeys = keys;
  "aic2-api-key.age".publicKeys = keys;
  "gemini-personal-api-key.age".publicKeys = keys;
  "rchat-api-key.age".publicKeys = keys;
}
